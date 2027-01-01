// PARITY_SPEC: docs/feature-parity/thermal-and-60hz-preview-perf.md
import AVFoundation
import CryptoKit
import Darwin
import ImageIO
import UIKit

private actor ThumbnailDecodeSlots {
    static let shared = ThumbnailDecodeSlots()
    private var active = 0
    private var waiting: [(UUID, CheckedContinuation<Bool, Never>)] = []
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < 2 { active += 1; return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiting.append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) {
        guard let i = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: i).1.resume(returning: false)
    }
    func release() {
        if waiting.isEmpty { active -= 1 }
        else { waiting.removeFirst().1.resume(returning: true) }
    }
}

actor ThumbnailCache {
    static let shared = ThumbnailCache()
    private struct Request {
        let task: Task<UIImage?, Never>
        var readers: Set<UUID>
    }
    private let cache = NSCache<NSString, UIImage>()
    private var requests: [String: Request] = [:]
    #if DEBUG
    private(set) var diskHitCount = 0
    private(set) var sourceDecodeCount = 0
    #endif
    private static let didPruneDiskLock = NSLock()
    private nonisolated(unsafe) static var didPruneDiskOnLaunch = false
    private nonisolated(unsafe) static var bytesWrittenSincePrune: Int64 = 0
    private nonisolated(unsafe) static var isPruningDisk = false
    static let incrementalPruneTriggerBytes: Int64 = 8 * 1024 * 1024
    private let diskFolder: URL?
    init(diskCacheDirectory: URL? = nil) {
        if let diskCacheDirectory {
            try? FileManager.default.createDirectory(at: diskCacheDirectory, withIntermediateDirectories: true)
            diskFolder = diskCacheDirectory
        } else if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let folder = caches.appendingPathComponent("CamThumbnailsV1", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            diskFolder = folder
        } else {
            diskFolder = nil
        }
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 256
        if diskCacheDirectory == nil, let folder = diskFolder {
            Self.scheduleLaunchPruneIfNeeded(folder: folder)
        }
    }

    private nonisolated static func scheduleLaunchPruneIfNeeded(folder: URL) {
        didPruneDiskLock.lock()
        let shouldRun = !didPruneDiskOnLaunch && !isPruningDisk
        didPruneDiskOnLaunch = true
        if shouldRun { isPruningDisk = true }
        didPruneDiskLock.unlock()
        guard shouldRun else { return }
        Task.detached(priority: .background) {
            pruneDiskCache(in: folder, maximumBytes: 48 * 1024 * 1024, targetBytes: 36 * 1024 * 1024)
            didPruneDiskLock.lock()
            isPruningDisk = false
            didPruneDiskLock.unlock()
        }
    }

    private nonisolated static func recordDiskWriteAndPruneIfNeeded(bytes: Int64, folder: URL) {
        didPruneDiskLock.lock()
        bytesWrittenSincePrune += bytes
        let shouldRun = bytesWrittenSincePrune >= incrementalPruneTriggerBytes && !isPruningDisk
        if shouldRun {
            bytesWrittenSincePrune = 0
            isPruningDisk = true
        }
        didPruneDiskLock.unlock()
        guard shouldRun else { return }
        Task.detached(priority: .background) {
            pruneDiskCache(in: folder, maximumBytes: 48 * 1024 * 1024, targetBytes: 36 * 1024 * 1024)
            didPruneDiskLock.lock()
            isPruningDisk = false
            didPruneDiskLock.unlock()
        }
    }

    nonisolated static func pruneDiskCache(in folder: URL, maximumBytes: Int64, targetBytes: Int64) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
            let size = Int64(values.fileSize ?? 0)
            total += size
            entries.append((url, values.contentModificationDate ?? .distantPast, size))
        }
        guard total > maximumBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries where total > targetBytes {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    private nonisolated static func bucket(for maximumPixelSize: Int) -> Int {
        switch maximumPixelSize {
        case ..<180: return 160
        case ..<320: return 240
        case ..<720: return 640
        case ..<1200: return 960
        default: return maximumPixelSize
        }
    }

    private nonisolated static func fileSignature(path: String) -> (sec: Int, nsec: Int, size: Int64) {
        var st = Darwin.stat()
        guard path.withCString({ Darwin.fstatat(AT_FDCWD, $0, &st, 0) }) == 0 else { return (0, 0, 0) }
        return (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size)
    }

    func image(url: URL, kind: CaptureKind, maximumPixelSize: Int) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let targetBucket = Self.bucket(for: maximumPixelSize)
        // Low-level POSIX stat avoids Foundation dictionary/NSDate allocations on
        // every scroll cell while still invalidating immediately if a file changes.
        let sig = Self.fileSignature(path: url.path)
        let key = "\(url.path)|\(kind.rawValue)|\(targetBucket)|\(sig.sec).\(sig.nsec)|\(sig.size)"
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let id = UUID()
        let diskCacheURL = (targetBucket <= 960 && sig.size > 0) ? diskCacheFile(for: key) : nil
        let task: Task<UIImage?, Never>
        if var current = requests[key] {
            current.readers.insert(id); requests[key] = current; task = current.task
        } else {
            task = Task.detached(priority: .utility) { [weak self] in
                if let diskCacheURL, let cached = Self.readCachedThumbnail(at: diskCacheURL, maximumPixelSize: targetBucket) {
                    #if DEBUG
                    await self?.recordDiskHit()
                    #endif
                    return cached
                }
                guard await ThumbnailDecodeSlots.shared.acquire() else { return nil }
                let result = await Self.decode(url: url, kind: kind, maximumPixelSize: targetBucket)
                await ThumbnailDecodeSlots.shared.release()
                if let result {
                    #if DEBUG
                    await self?.recordSourceDecode()
                    #endif
                    if let diskCacheURL {
                        Self.writeCachedThumbnail(result, to: diskCacheURL)
                    }
                }
                return result
            }
            requests[key] = Request(task: task, readers: [id])
        }
        return await withTaskCancellationHandler {
            let result = await task.value
            release(key: key, reader: id)
            guard !Task.isCancelled else { return nil }
            if let result, let cg = result.cgImage {
                cache.setObject(result, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
            }
            return result
        } onCancel: { Task { await self.release(key: key, reader: id) } }
    }

    #if DEBUG
    private func recordDiskHit() { diskHitCount += 1 }
    private func recordSourceDecode() { sourceDecodeCount += 1 }
    #endif

    private func diskCacheFile(for key: String) -> URL? {
        guard let diskFolder else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return diskFolder.appendingPathComponent(digest + ".jpg")
    }

    private func release(key: String, reader: UUID) {
        guard var current = requests[key], current.readers.remove(reader) != nil else { return }
        if current.readers.isEmpty { requests.removeValue(forKey: key); current.task.cancel() }
        else { requests[key] = current }
    }

    private nonisolated static func readCachedThumbnail(at url: URL, maximumPixelSize: Int) -> UIImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }
    }

    private nonisolated static func writeCachedThumbnail(_ image: UIImage, to url: URL) {
        var writtenBytes: Int64 = 0
        autoreleasepool {
            guard let data = image.jpegData(compressionQuality: 0.82) else { return }
            if (try? data.write(to: url, options: .atomic)) != nil {
                writtenBytes = Int64(data.count)
            }
        }
        if writtenBytes > 0 {
            recordDiskWriteAndPruneIfNeeded(bytes: writtenBytes, folder: url.deletingLastPathComponent())
        }
    }

    private nonisolated static func eagerBitmap(_ cgImage: CGImage) -> CGImage {
        let width = cgImage.width, height = cgImage.height
        guard width > 0, height > 0, width * height <= 1024 * 1024,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return cgImage
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? cgImage
    }

    private nonisolated static func decode(url: URL, kind: CaptureKind, maximumPixelSize: Int) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let ext = url.pathExtension.lowercased()
        let isImageFile = ["jpg", "jpeg", "heic", "heif", "png"].contains(ext)
        if kind == .photo || isImageFile {
            return autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
                      ] as CFDictionary), !Task.isCancelled else { return nil }
                return UIImage(cgImage: image)
            }
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize)
        return await withTaskCancellationHandler {
            guard !Task.isCancelled, let result = try? await generator.image(at: .zero), !Task.isCancelled else { return nil }
            return UIImage(cgImage: eagerBitmap(result.image))
        } onCancel: { generator.cancelAllCGImageGeneration() }
    }
}
