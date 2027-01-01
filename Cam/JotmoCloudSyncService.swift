// PARITY_SPEC: docs/feature-parity/arkcam-cloud-storage.md
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Network
import UIKit

struct CloudSyncStore: Sendable {
    let disk: LibraryDisk

    func recordURL(for id: UUID) -> URL {
        disk.folder(for: id).appendingPathComponent("cloud-sync.json")
    }

    func load(for id: UUID) -> CloudSyncRecord? {
        let url = recordURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CloudSyncRecord.self, from: data)
    }

    func save(_ record: CloudSyncRecord, for id: UUID) throws {
        let folder = disk.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        try data.write(to: recordURL(for: id), options: .atomic)
    }

    func loadAll(ids: [UUID]) -> [UUID: CloudSyncRecord] {
        var result: [UUID: CloudSyncRecord] = [:]
        for id in ids {
            if let record = load(for: id) {
                result[id] = record
            }
        }
        return result
    }

    func localOriginalBytes(for item: MemoryItem) -> Int64 {
        let folder = disk.folder(for: item.id)
        let fm = FileManager.default
        var total: Int64 = 0
        for (_, name) in CloudSlotKind.expectedSlots(for: item) {
            let url = folder.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value {
                total += max(0, size)
            }
        }
        return total
    }

    func existingOriginalSlotFiles(for item: MemoryItem) -> [(CloudSlotKind, String, URL, Int64, Double)] {
        let folder = disk.folder(for: item.id)
        let fm = FileManager.default
        var result: [(CloudSlotKind, String, URL, Int64, Double)] = []
        for (kind, name) in CloudSlotKind.expectedSlots(for: item) {
            let url = folder.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0 else { continue }
            let mod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            result.append((kind, name, url, size, mod))
        }
        return result
    }

    static func sha256File(url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let done = try autoreleasepool { () -> Bool in
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else {
                    return true
                }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
            try Task.checkCancellation()
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Generates and validates ~40KB JPEG thumbnails before any local original can be removed.
    func generateAndVerifyThumbnails(for item: MemoryItem) async throws -> [String] {
        let folder = disk.folder(for: item.id)
        var generated: [String] = []
        let targets: [(Bool, String?)] = [
            (false, item.rearFile),
            (true, item.frontFile)
        ]
        for (front, sourceName) in targets {
            guard let sourceName, CloudSyncSafety.isSafeMediaFilename(sourceName) else { continue }
            let sourceURL = folder.appendingPathComponent(sourceName)
            guard FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw CamError.message("原片不存在，无法生成缩略图：\(sourceName)")
            }
            let thumbName = front ? "front-thumb.jpg" : "rear-thumb.jpg"
            let thumbURL = folder.appendingPathComponent(thumbName)
            let cgImage = try await Self.decodeThumbnailImage(url: sourceURL, kind: item.kind, maxPixelSize: 640)
            let uiImage = UIImage(cgImage: cgImage)
            guard let data = uiImage.jpegData(compressionQuality: 0.72), !data.isEmpty else {
                throw CamError.message("缩略图编码失败：\(thumbName)")
            }
            try data.write(to: thumbURL, options: .atomic)
            // Verify written thumbnail is decodable on disk before allowing offload.
            guard let verifySource = CGImageSourceCreateWithURL(thumbURL as CFURL, nil),
                  CGImageSourceCreateImageAtIndex(verifySource, 0, nil) != nil else {
                throw CamError.message("缩略图回读校验失败：\(thumbName)")
            }
            generated.append(thumbName)
        }
        guard !generated.isEmpty else {
            throw CamError.message("未能生成任何有效缩略图，已取消释放本地空间")
        }
        return generated
    }

    func removeOriginalFilesOnly(for item: MemoryItem) throws -> Int64 {
        let folder = disk.folder(for: item.id)
        let fm = FileManager.default
        var freed: Int64 = 0
        for (_, fileName) in CloudSlotKind.expectedSlots(for: item) {
            let url = folder.appendingPathComponent(fileName)
            guard fm.fileExists(atPath: url.path) else { continue }
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            try fm.removeItem(at: url)
            freed += max(0, size)
        }
        return freed
    }

    static func encodeManifestJSON(_ item: MemoryItem) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(item)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CamError.message("回忆清单编码失败")
        }
        return json
    }

    static func manifestHash(_ json: String) -> String {
        SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeThumbnailImage(url: URL, kind: CaptureKind, maxPixelSize: Int) async throws -> CGImage {
        if kind == .photo {
            return try autoreleasepool {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                      ] as CFDictionary) else {
                    throw CamError.message("无法解码照片缩略图")
                }
                return image
            }
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let result = try await generator.image(at: .zero)
        return result.image
    }
}

final class CloudNetworkMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.tison.dualcam.cloud-network")
    private let lock = NSLock()
    private var _isConnected = true
    private var _isOnWiFi = false
    var onChange: (@Sendable (Bool, Bool) -> Void)?

    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return _isConnected }
    var isOnWiFi: Bool { lock.lock(); defer { lock.unlock() }; return _isOnWiFi }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let connected = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            self.lock.lock()
            self._isConnected = connected
            self._isOnWiFi = wifi
            let cb = self.onChange
            self.lock.unlock()
            cb?(connected, wifi)
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }
}

@MainActor
final class JotmoCloudSyncService: ObservableObject {
    static let shared = JotmoCloudSyncService()

    static let autoBackupKey = "jotmoAutoBackupOnWiFi"
    static let autoReclaim7DaysKey = "jotmoAutoReclaimAfter7Days"

    @Published var autoBackupOnWiFi: Bool {
        didSet { UserDefaults.standard.set(autoBackupOnWiFi, forKey: Self.autoBackupKey) }
    }
    @Published var autoReclaimAfter7Days: Bool {
        didSet { UserDefaults.standard.set(autoReclaimAfter7Days, forKey: Self.autoReclaim7DaysKey) }
    }

    @Published private(set) var records: [UUID: CloudSyncRecord] = [:]
    @Published private(set) var remoteSlotURLs: [UUID: [String: CloudMemorySlotURL]] = [:]
    @Published private(set) var activeProgress: [UUID: Double] = [:]
    @Published private(set) var activePhases: [UUID: CloudSyncBadgeState] = [:]
    @Published private(set) var storageBreakdown = CloudStorageBreakdown()
    @Published private(set) var isConnected = true
    @Published private(set) var isOnWiFi = false
    @Published private(set) var isBackingUp = false
    @Published private(set) var isSyncingList = false
    @Published private(set) var isReclaiming = false
    @Published private(set) var downloadingIDs: Set<UUID> = []
    @Published private(set) var syncStatusText = ""
    @Published private(set) var lastSyncError: String?
    @Published private(set) var routeUnavailableMessage: String?
    @Published private(set) var isCameraGateBlocked = false

    let auth: JotmoAuthService
    private let network = CloudNetworkMonitor()
    private var activeTask: Task<Void, Never>?
    private var backupTaskToken: UInt64 = 0
    private var breakdownTask: Task<Void, Never>?
    private var lastBreakdownRefreshAt: TimeInterval = 0
    private var downloadTasks: [UUID: Task<Void, Error>] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var cameraVisible = false
    private var capturing = false
    private var thermalState: ProcessInfo.ThermalState = .nominal
    private var pressure: CameraPressureLevel = .normal
    private var lowPower = false
    private var lastLoadedDiskRoot: URL?
    private let maxProcessingPolls = 30

    init(auth: JotmoAuthService = .shared) {
        self.auth = auth
        self.autoBackupOnWiFi = UserDefaults.standard.object(forKey: Self.autoBackupKey) as? Bool ?? true
        self.autoReclaimAfter7Days = UserDefaults.standard.object(forKey: Self.autoReclaim7DaysKey) as? Bool ?? false
        network.onChange = { [weak self] connected, wifi in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isConnected = connected
                self.isOnWiFi = wifi
            }
        }
        network.start()
    }

    deinit {
        network.stop()
    }

    // MARK: - Camera Performance Gate

    /// Called by CaptureScreen alongside AutoAlbumSaver updates.
    /// Strictly pauses uploads/downloads whenever the viewfinder is active or device is hot.
    func updateCaptureGate(
        cameraVisible: Bool,
        capturing: Bool,
        energy: CaptureEnergyState,
        pressure: CameraPressureLevel,
        items: [MemoryItem],
        disk: LibraryDisk,
        library: MediaLibrary? = nil
    ) {
        self.cameraVisible = cameraVisible
        self.capturing = capturing
        self.thermalState = energy.thermal
        self.lowPower = energy.lowPower
        self.pressure = pressure

        let blocked = cameraVisible || capturing || energy.thermal == .serious || energy.thermal == .critical || pressure >= .serious
        if isCameraGateBlocked != blocked { isCameraGateBlocked = blocked }
        if blocked {
            cancelActiveTransfers(reason: cameraVisible ? "相机取景中，已暂停云传输" : "设备负载或温度较高，已暂停云传输")
            return
        }

        if lastLoadedDiskRoot != disk.root || (records.isEmpty && !items.isEmpty) {
            reloadLocalRecords(for: items, disk: disk)
        } else {
            refreshStorageBreakdown(for: items, disk: disk, throttled: true)
        }

        // Auto backup only when user opted in, on Wi-Fi, bound & not pending cancellation, and outside camera.
        if autoBackupOnWiFi, isOnWiFi, isConnected, auth.isBound, !auth.isPendingCancellation,
           !lowPower, !isBackingUp, !isReclaiming {
            let hasPending = items.contains { item in
                guard item.isComplete else { return false }
                let record = records[item.id]
                if let record, record.cloudDeleted || record.localState != .present { return false }
                if let record, record.userId == auth.session?.userId,
                   record.environment == auth.environment, record.isFullyUpserted { return false }
                return true
            }
            if hasPending, let library {
                startBackup(items: items, library: library, requireWiFi: true)
            }
        }
    }

    func cancelActiveTransfers(reason: String? = nil, clearRemoteCache: Bool = false) {
        if clearRemoteCache {
            remoteSlotURLs.removeAll()
        }
        if let activeTask {
            backupTaskToken &+= 1
            activeTask.cancel()
            self.activeTask = nil
            isBackingUp = false
            activePhases.removeAll()
            activeProgress.removeAll()
            if let reason { syncStatusText = reason }
            endBackgroundTask()
        }
        if !downloadTasks.isEmpty {
            downloadTasks.values.forEach { $0.cancel() }
            downloadTasks.removeAll()
            downloadingIDs.removeAll()
        }
    }

    // MARK: - Local Records & Breakdown

    func reloadLocalRecords(for items: [MemoryItem], disk: LibraryDisk) {
        lastLoadedDiskRoot = disk.root
        let store = CloudSyncStore(disk: disk)
        var loaded = store.loadAll(ids: items.map(\.id))
        // Reconcile any interrupted `.reclaiming` state left by a crash during offload.
        for item in items {
            guard var rec = loaded[item.id], rec.localState == .reclaiming else { continue }
            let reconciled = Self.reconcileReclaimingRecord(rec, item: item, disk: disk)
            if reconciled != rec {
                rec = reconciled
                try? store.save(rec, for: item.id)
                loaded[item.id] = rec
            }
        }
        records = loaded
        refreshStorageBreakdown(for: items, disk: disk)
    }

    static func reconcileReclaimingRecord(_ record: CloudSyncRecord, item: MemoryItem, disk: LibraryDisk) -> CloudSyncRecord {
        guard record.localState == .reclaiming else { return record }
        let folder = disk.folder(for: item.id)
        let fm = FileManager.default
        let expected = CloudSlotKind.expectedSlots(for: item)
        let existingCount = expected.filter { fm.fileExists(atPath: folder.appendingPathComponent($0.1).path) }.count
        var next = record
        if !expected.isEmpty && existingCount == expected.count {
            // All originals still exist locally: roll back cleanly to present.
            next.localState = .present
            next.offloadIntentAt = nil
        } else if existingCount == 0 && record.isFullyUpserted {
            // Originals already deleted and cloud proof is intact: finish transition to offloaded.
            next.localState = .offloaded
            next.offloadedAt = next.offloadedAt ?? Date()
        } else {
            // Partial removal: keep offloaded marker only when cloud backup is verified; otherwise flag error.
            if record.isFullyUpserted {
                next.localState = .offloaded
                next.lastError = "上次释放本地空间未完全收尾，可按需重新回拉原片"
            } else {
                next.localState = .present
                next.lastError = "本地原片不完整，请检查并重新备份"
            }
        }
        return next
    }

    func refreshStorageBreakdown(for items: [MemoryItem], disk: LibraryDisk, throttled: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        if throttled && (breakdownTask != nil || now - lastBreakdownRefreshAt < 2.0) { return }
        lastBreakdownRefreshAt = now
        breakdownTask?.cancel()
        let activeUID = auth.session?.userId
        let env = auth.environment
        let pendingCancel = auth.isPendingCancellation
        let snapshotRecords = records
        breakdownTask = Task { [weak self] in
            let next = await Task.detached(priority: .utility) { () -> CloudStorageBreakdown in
                let store = CloudSyncStore(disk: disk)
                let albumStore = AlbumSaveStore(disk: disk)
                var result = CloudStorageBreakdown()
                for item in items {
                    if Task.isCancelled { return result }
                    let record = snapshotRecords[item.id]
                    if record?.localState == .offloaded && record?.userId == activeUID && record?.environment == env {
                        result.offloadedCount += 1
                        continue
                    }
                    let bytes = store.localOriginalBytes(for: item)
                    result.localOriginalBytes += bytes
                    if let record, record.userId == activeUID, record.environment == env, record.isFullyUpserted, !record.cloudDeleted {
                        result.backedUpCount += 1
                        let receipt = try? albumStore.receipt(item.id)
                        switch ReclaimEligibility.evaluate(
                            item: item,
                            record: record,
                            activeUserId: activeUID,
                            activeEnvironment: env,
                            pendingCancellation: pendingCancel,
                            albumReceipt: receipt,
                            localBytes: bytes
                        ) {
                        case .eligible(let reclaimable):
                            result.reclaimableBytes += reclaimable
                            result.reclaimableCount += 1
                        case .blocked:
                            if item.albumSaveMode != nil, receipt?.phase != .saved {
                                result.blockedByAlbumCount += 1
                            }
                        }
                    } else if item.isComplete, record?.cloudDeleted != true, record?.localState != .offloaded {
                        result.pendingCount += 1
                    }
                }
                return result
            }.value
            guard let self, !Task.isCancelled else { return }
            self.storageBreakdown = next
            self.breakdownTask = nil
        }
    }

    func badgeState(for item: MemoryItem) -> CloudSyncBadgeState {
        if let active = activePhases[item.id] { return active }
        guard let record = records[item.id] else {
            return auth.isBound ? .pendingUpload : .localOnly
        }
        if record.cloudDeleted { return .cloudDeleted }
        if record.userId != auth.session?.userId || record.environment != auth.environment {
            return record.localState == .offloaded ? .error("原片已在其他账号释放") : (auth.isBound ? .pendingUpload : .localOnly)
        }
        if record.localState == .offloaded {
            return record.isCloudOrigin ? .cloudOnly : .offloaded
        }
        if record.isFullyUpserted { return .backedUp }
        if let err = record.lastError, !err.isEmpty { return .error(err) }
        if record.slots.values.contains(where: { $0.phase == .processing }) { return .processing }
        return .pendingUpload
    }

    func remotePreviewURL(for item: MemoryItem, front: Bool) -> URL? {
        let key = front ? CloudSlotKind.front.rawValue : CloudSlotKind.rear.rawValue
        let slot = remoteSlotURLs[item.id]?[key]
        guard let raw = slot?.previewURL ?? (item.kind == .photo ? slot?.downloadURL : nil),
              let url = URL(string: raw),
              CloudSyncSafety.isTrustedHTTPSURL(url) else { return nil }
        return url
    }

    func remoteVideoStreamURL(for item: MemoryItem) -> URL? {
        guard item.kind == .video else { return nil }
        let preferred = item.layout().frontIsPrimary ? CloudSlotKind.front.rawValue : CloudSlotKind.rear.rawValue
        let fallback = item.layout().frontIsPrimary ? CloudSlotKind.rear.rawValue : CloudSlotKind.front.rawValue
        let slot = remoteSlotURLs[item.id]?[preferred] ?? remoteSlotURLs[item.id]?[fallback]
        guard let raw = slot?.downloadURL, let url = URL(string: raw), CloudSyncSafety.isTrustedHTTPSURL(url) else { return nil }
        return url
    }

    func expectedRemoteBytes(for item: MemoryItem) -> Int64 {
        if let slots = remoteSlotURLs[item.id], !slots.isEmpty {
            return slots.values.reduce(0) { $0 + max(0, $1.size) }
        }
        return max(0, records[item.id]?.cloudTotalBytes ?? 0)
    }

    // MARK: - Backup Pipeline

    func startBackup(items: [MemoryItem], library: MediaLibrary, requireWiFi: Bool = false) {
        guard !isBackingUp else { return }
        guard let session = auth.session else {
            lastSyncError = "请先绑定即我账号"
            return
        }
        guard !auth.isPendingCancellation else {
            lastSyncError = "账号处于注销冷静期，已暂停备份"
            return
        }
        guard !isCameraGateBlocked else {
            syncStatusText = "返回相机后已暂停备份，离开取景页将自动继续"
            return
        }
        if requireWiFi && !isOnWiFi {
            syncStatusText = "等待连接 Wi-Fi 后自动备份"
            return
        }
        let startGen = auth.sessionGeneration
        let env = auth.environment
        let disk = library.disk
        backupTaskToken &+= 1
        let myToken = backupTaskToken
        isBackingUp = true
        lastSyncError = nil
        routeUnavailableMessage = nil
        beginBackgroundTask()

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.backupTaskToken == myToken {
                    self.isBackingUp = false
                    self.activeTask = nil
                    self.activePhases.removeAll()
                    self.activeProgress.removeAll()
                    self.endBackgroundTask()
                    self.refreshStorageBreakdown(for: library.items, disk: disk)
                }
            }
            let candidates = items.filter { item in
                guard item.isComplete else { return false }
                let rec = self.records[item.id]
                if let rec, rec.cloudDeleted || rec.localState != .present { return false }
                if let rec, rec.userId == session.userId, rec.environment == env, rec.isFullyUpserted { return false }
                return true
            }.sorted { $0.captureDate < $1.captureDate }

            guard !candidates.isEmpty else {
                self.syncStatusText = "全部原片均已备份"
                return
            }

            var uploadedCount = 0
            for item in candidates {
                guard !Task.isCancelled, !self.isCameraGateBlocked,
                      self.auth.sessionGeneration == startGen else { break }
                if requireWiFi && !self.isOnWiFi {
                    self.syncStatusText = "Wi-Fi 已断开，备份已暂停"
                    break
                }
                do {
                    self.syncStatusText = "正在备份（\(uploadedCount + 1)/\(candidates.count)）"
                    try await self.backupSingleMemory(item: item, session: session, environment: env, generation: startGen, disk: disk)
                    uploadedCount += 1
                    self.refreshStorageBreakdown(for: library.items, disk: disk)
                } catch is CancellationError {
                    break
                } catch let error as JotmoAPIError where error == .sessionChanged {
                    break
                } catch let error as JotmoAPIError {
                    if case .routeUnavailable(let msg) = error {
                        self.routeUnavailableMessage = msg
                        self.lastSyncError = msg
                        self.syncStatusText = msg
                        break
                    }
                    self.lastSyncError = error.localizedDescription
                    self.activePhases[item.id] = .error(error.localizedDescription)
                } catch {
                    self.lastSyncError = error.localizedDescription
                    self.activePhases[item.id] = .error(error.localizedDescription)
                }
            }
            if uploadedCount > 0 {
                self.syncStatusText = "已完成 \(uploadedCount) 条回忆备份"
                if self.autoReclaimAfter7Days {
                    await self.reclaimEligible(items: library.items, library: library, olderThanDays: 7)
                }
                await self.auth.refreshAccountOverview()
            }
        }
    }

    private func backupSingleMemory(
        item: MemoryItem,
        session: JotmoSession,
        environment env: JotmoEnvironment,
        generation startGen: Int,
        disk: LibraryDisk
    ) async throws {
        let store = CloudSyncStore(disk: disk)
        let files = store.existingOriginalSlotFiles(for: item)
        guard !files.isEmpty else { return }

        var record = store.load(for: item.id)
        if record == nil || record?.userId != session.userId || record?.environment != env {
            record = CloudSyncRecord(
                userId: session.userId,
                environment: env,
                memoryUID: item.id.uuidString.lowercased(),
                localState: .present,
                expectedSlots: files.map(\.0)
            )
        }
        guard var currentRecord = record, !currentRecord.cloudDeleted else { return }
        currentRecord.expectedSlots = files.map(\.0)
        currentRecord.lastError = nil
        try store.save(currentRecord, for: item.id)
        records[item.id] = currentRecord

        let totalBytes = max(1, files.reduce(Int64(0)) { $0 + $1.3 })
        var completedBytes: Int64 = 0
        let api = auth.api
        let coordinator = auth.coordinator

        for (slotKind, fileName, fileURL, size, modTime) in files {
            try Task.checkCancellation()
            guard !isCameraGateBlocked, auth.sessionGeneration == startGen else {
                throw JotmoAPIError.sessionChanged
            }
            var slot = currentRecord.slots[slotKind.rawValue] ?? CloudSlotSyncState(
                slot: slotKind,
                fileName: fileName,
                expectedSize: size,
                fileModifiedAt: modTime,
                sha256: nil,
                mimeType: slotKind.mimeType(for: fileName, captureKind: item.kind),
                fileKind: slotKind.fileKind(for: item.kind)
            )

            // Invalidate stale upload checkpoint if the local file changed on disk.
            if slot.expectedSize != size || (slot.fileModifiedAt != nil && abs((slot.fileModifiedAt ?? 0) - modTime) > 0.001) {
                slot = CloudSlotSyncState(
                    slot: slotKind,
                    fileName: fileName,
                    expectedSize: size,
                    fileModifiedAt: modTime,
                    sha256: nil,
                    mimeType: slotKind.mimeType(for: fileName, captureKind: item.kind),
                    fileKind: slotKind.fileKind(for: item.kind)
                )
            }

            if slot.phase == .upserted || slot.phase == .ready, !(slot.fileAssetUID ?? "").isEmpty {
                completedBytes += size
                activeProgress[item.id] = Double(completedBytes) / Double(totalBytes)
                continue
            }

            // Step 1: Streaming SHA-256
            if slot.sha256 == nil {
                activePhases[item.id] = .uploading
                slot.phase = .hashing
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)
                let hashTask = Task.detached(priority: .utility) {
                    try CloudSyncStore.sha256File(url: fileURL)
                }
                let digest = try await withTaskCancellationHandler {
                    try await hashTask.value
                } onCancel: {
                    hashTask.cancel()
                }
                slot.sha256 = digest
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)
            }

            guard let sha256 = slot.sha256 else { continue }

            // Step 2: Prepare + upload bytes (DirectPut <= 8 MiB, Multipart > 8 MiB)
            let isMultipart = size > CloudSyncSafety.maxDirectPutBytes
            if slot.phase != .processing || (slot.uploadSessionUID ?? "").isEmpty {
                activePhases[item.id] = .uploading
                let uploadMode = isMultipart ? 2 : 1
                let prepareReq = JotmoPrepareUploadRequest(
                    storageScheme: "c_blob_v1",
                    ownerNamespace: "arkcam",
                    plannedSize: size,
                    fileHash: sha256,
                    mimeType: slot.mimeType,
                    fileKind: slot.fileKind,
                    uploadMode: uploadMode,
                    displayName: fileName
                )
                let prepared = try await coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
                    try await api.post(
                        baseURL: env.recordBaseURL,
                        path: "/api/v1/files/prepare-upload",
                        body: prepareReq,
                        bearerToken: token,
                        mode: .record,
                        responseType: JotmoPrepareUploadResponse.self
                    )
                }
                let previousSessionUID = slot.uploadSessionUID
                if previousSessionUID != prepared.uploadSessionUID {
                    // Never reuse ETags or part checkpoints from a superseded upload session.
                    slot.multipartParts = []
                    slot.storageETag = nil
                }
                slot.uploadSessionUID = prepared.uploadSessionUID
                slot.storageScheme = prepared.storageScheme
                slot.storageKey = prepared.storageKey
                slot.uploadMode = prepared.uploadMode
                slot.multipartPartSize = prepared.multipartPartSize
                slot.multipartPartCount = prepared.multipartPartCount
                slot.phase = .uploading
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)

                var storageETag = ""
                if prepared.uploadMode == 1 {
                    guard let uploadURLRaw = prepared.uploadURL, let uploadURL = URL(string: uploadURLRaw) else {
                        throw JotmoAPIError.invalidResponse("prepare-upload 缺少直传地址")
                    }
                    storageETag = try await api.putPresignedSlice(
                        url: uploadURL,
                        headers: prepared.uploadHeaders ?? [:],
                        fileURL: fileURL,
                        offset: 0,
                        length: Int(size)
                    )
                    slot.multipartParts = []
                } else {
                    let partSize = max(1, prepared.multipartPartSize ?? CloudSyncSafety.multipartChunkBytes)
                    let partCount = prepared.multipartPartCount ?? Int((size + partSize - 1) / partSize)
                    guard partCount >= 1, partCount <= 10_000 else {
                        throw JotmoAPIError.invalidResponse("分片数量异常（\(partCount)）")
                    }
                    var partURLMap: [Int32: JotmoMultipartPartSignDTO] = [:]
                    for p in prepared.multipartParts ?? [] { partURLMap[p.partNumber] = p }
                    var uploadedParts = Dictionary(uniqueKeysWithValues: slot.multipartParts.map { ($0.partNumber, $0.etag) })

                    for partIndex in 1...partCount {
                        try Task.checkCancellation()
                        guard !isCameraGateBlocked, auth.sessionGeneration == startGen else {
                            throw JotmoAPIError.sessionChanged
                        }
                        let partNumber = Int32(partIndex)
                        if uploadedParts[partNumber] != nil { continue }
                        let signDTO: JotmoMultipartPartSignDTO
                        if let existing = partURLMap[partNumber] {
                            signDTO = existing
                        } else {
                            let missing = Array(partNumber...Int32(partCount)).filter { uploadedParts[$0] == nil }
                            let signed = try await coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
                                try await api.post(
                                    baseURL: env.recordBaseURL,
                                    path: "/api/v1/files/multipart/parts/sign",
                                    body: JotmoSignPartsRequest(uploadSessionUID: prepared.uploadSessionUID, partNumbers: missing),
                                    bearerToken: token,
                                    mode: .record,
                                    responseType: JotmoSignPartsResponse.self
                                )
                            }
                            for p in signed.parts ?? [] { partURLMap[p.partNumber] = p }
                            guard let refreshed = partURLMap[partNumber] else {
                                throw JotmoAPIError.invalidResponse("缺少分片 \(partNumber) 签名地址")
                            }
                            signDTO = refreshed
                        }
                        guard let partURL = URL(string: signDTO.uploadURL) else {
                            throw JotmoAPIError.invalidResponse("分片上传地址无效")
                        }
                        let offset = UInt64(Int64(partIndex - 1) * partSize)
                        let remaining = size - Int64(offset)
                        let chunkLen = Int(min(partSize, remaining))
                        let etag = try await api.putPresignedSlice(
                            url: partURL,
                            headers: signDTO.uploadHeaders ?? [:],
                            fileURL: fileURL,
                            offset: offset,
                            length: chunkLen
                        )
                        uploadedParts[partNumber] = etag
                        slot.multipartParts = uploadedParts.keys.sorted().map { CloudMultipartPart(partNumber: $0, etag: uploadedParts[$0] ?? "") }
                        currentRecord.slots[slotKind.rawValue] = slot
                        try store.save(currentRecord, for: item.id)
                        let slotDone = min(size, Int64(offset) + Int64(chunkLen))
                        activeProgress[item.id] = Double(completedBytes + slotDone) / Double(totalBytes)
                    }
                }
                // Save ETag / parts checkpoint before calling complete-upload.
                slot.phase = .processing
                if !storageETag.isEmpty {
                    slot.storageETag = storageETag
                }
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)
                let assetUID = try await completeWithPolling(
                    sessionUID: prepared.uploadSessionUID,
                    uploadedSize: size,
                    storageETag: storageETag,
                    multipartParts: slot.multipartParts,
                    userId: session.userId,
                    environment: env
                )
                slot.fileAssetUID = assetUID
                slot.phase = .ready
                slot.retryAfterMS = nil
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)
            } else if let sessionUID = slot.uploadSessionUID {
                // Resume processing poll from persisted checkpoint without re-uploading bytes.
                activePhases[item.id] = .processing
                let assetUID = try await completeWithPolling(
                    sessionUID: sessionUID,
                    uploadedSize: size,
                    storageETag: slot.storageETag ?? "",
                    multipartParts: slot.multipartParts,
                    userId: session.userId,
                    environment: env
                )
                slot.fileAssetUID = assetUID
                slot.phase = .ready
                currentRecord.slots[slotKind.rawValue] = slot
                try store.save(currentRecord, for: item.id)
            }

            completedBytes += size
            activeProgress[item.id] = Double(completedBytes) / Double(totalBytes)
        }

        // Step 3: Upsert ArkCam memory manifest with ALL slot asset UIDs
        let manifestJSON = try CloudSyncStore.encodeManifestJSON(item)
        let upsertReq = ArkCamMemoryUpsertRequest(
            memoryUID: item.id.uuidString.lowercased(),
            kind: item.kind.rawValue,
            captureTimestampMS: Int64(item.captureDate.timeIntervalSince1970 * 1000),
            durationSec: item.duration ?? 0,
            isLivePhoto: item.isLivePhoto,
            memoryManifestJSON: manifestJSON,
            slots: ArkCamMemorySlotsInput(
                rear: currentRecord.assetUID(for: .rear) ?? "",
                front: currentRecord.assetUID(for: .front) ?? "",
                rearLive: currentRecord.assetUID(for: .rearLive) ?? "",
                frontLive: currentRecord.assetUID(for: .frontLive) ?? "",
                rearRaw: currentRecord.assetUID(for: .rearRaw) ?? "",
                frontRaw: currentRecord.assetUID(for: .frontRaw) ?? ""
            )
        )
        let upsertRes = try await coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
            try await api.post(
                baseURL: env.recordBaseURL,
                path: "/api/v1/arkcam/memories/upsert",
                body: upsertReq,
                bearerToken: token,
                mode: .record,
                responseType: ArkCamMemoryUpsertResponse.self
            )
        }
        guard upsertRes.totalBytes > 0 else {
            throw JotmoAPIError.invalidResponse("云端返回回忆总大小为 0，已阻止标记为已备份")
        }
        for kind in currentRecord.expectedSlots {
            currentRecord.slots[kind.rawValue]?.phase = .upserted
        }
        currentRecord.cloudTotalBytes = upsertRes.totalBytes
        currentRecord.upsertedAt = Date()
        currentRecord.lastSyncedManifestHash = CloudSyncStore.manifestHash(manifestJSON)
        currentRecord.lastError = nil
        try store.save(currentRecord, for: item.id)
        records[item.id] = currentRecord
        activePhases[item.id] = .backedUp
    }

    private func completeWithPolling(
        sessionUID: String,
        uploadedSize: Int64,
        storageETag: String,
        multipartParts: [CloudMultipartPart],
        userId: Int64,
        environment env: JotmoEnvironment
    ) async throws -> String {
        let api = auth.api
        let coordinator = auth.coordinator
        for attempt in 0..<maxProcessingPolls {
            try Task.checkCancellation()
            let req = JotmoCompleteUploadRequest(
                allowProcessing: true,
                uploadSessionUID: sessionUID,
                uploadedSize: uploadedSize,
                storageETag: storageETag,
                multipartParts: multipartParts
            )
            let res = try await coordinator.withValidToken(expectedUserId: userId) { token, _, _ in
                try await api.post(
                    baseURL: env.recordBaseURL,
                    path: "/api/v1/files/complete-upload",
                    body: req,
                    bearerToken: token,
                    mode: .record,
                    responseType: JotmoCompleteUploadResponse.self
                )
            }
            if res.completionStatus == "processing" {
                let waitMS = min(5000, max(500, res.retryAfterMS ?? (500 + attempt * 250)))
                try await Task.sleep(for: .milliseconds(waitMS))
                continue
            }
            guard let uid = res.fileAssetUID, !uid.isEmpty else {
                throw JotmoAPIError.invalidResponse("complete-upload 缺少 file_asset_uid")
            }
            return uid
        }
        throw JotmoAPIError.network("云端文件处理超时，下次备份将继续查询")
    }

    // MARK: - Safe Local Space Reclaim (Offload)

    @discardableResult
    func reclaimEligible(items: [MemoryItem], library: MediaLibrary, olderThanDays: Int? = nil) async -> (count: Int, freedBytes: Int64, skipped: Int, aborted: Bool) {
        guard !isReclaiming else { return (0, 0, 0, true) }
        guard let session = auth.session else {
            lastSyncError = "请先绑定即我账号"
            return (0, 0, 0, true)
        }
        guard !isCameraGateBlocked else {
            syncStatusText = "相机取景中，已暂停释放本地空间"
            return (0, 0, 0, true)
        }
        let startGen = auth.sessionGeneration
        let startEnv = auth.environment
        isReclaiming = true
        defer {
            isReclaiming = false
            refreshStorageBreakdown(for: library.items, disk: library.disk)
        }
        let store = CloudSyncStore(disk: library.disk)
        let albumStore = AlbumSaveStore(disk: library.disk)
        let cutoff = olderThanDays.map { Date().addingTimeInterval(-Double($0) * 86_400) }
        let ordered = items.sorted { $0.captureDate < $1.captureDate }

        var count = 0
        var freedTotal: Int64 = 0
        var skipped = 0
        var aborted = false

        for item in ordered {
            guard !Task.isCancelled, !isCameraGateBlocked,
                  auth.sessionGeneration == startGen, !auth.isPendingCancellation else {
                aborted = true
                break
            }
            if let cutoff, item.captureDate > cutoff { continue }
            guard var record = store.load(for: item.id) else { skipped += 1; continue }
            let localBytes = store.localOriginalBytes(for: item)
            let receipt = try? albumStore.receipt(item.id)
            guard case .eligible = ReclaimEligibility.evaluate(
                item: item,
                record: record,
                activeUserId: session.userId,
                activeEnvironment: startEnv,
                pendingCancellation: auth.isPendingCancellation,
                albumReceipt: receipt,
                localBytes: localBytes
            ) else {
                skipped += 1
                continue
            }

            do {
                // 1. Generate and verify persistent thumbnails BEFORE touching any original.
                let thumbs = try await store.generateAndVerifyThumbnails(for: item)
                guard auth.sessionGeneration == startGen, !isCameraGateBlocked else {
                    aborted = true
                    break
                }
                // 2. Persist reclaiming intent atomically BEFORE deleting originals.
                record.localState = .reclaiming
                record.offloadIntentAt = Date()
                record.thumbFiles = thumbs
                try store.save(record, for: item.id)
                // 3. Remove large original media files only; keep memory.json, cloud-sync.json, album receipts & thumbs.
                let freed = try store.removeOriginalFilesOnly(for: item)
                // 4. Mark offloaded cleanly.
                record.localState = .offloaded
                record.offloadedAt = Date()
                record.offloadFreedBytes = freed
                try store.save(record, for: item.id)
                records[item.id] = record
                count += 1
                freedTotal += freed
            } catch {
                lastSyncError = "释放本地空间失败：\(error.localizedDescription)"
                skipped += 1
            }
        }

        if count > 0 {
            syncStatusText = "已释放 \(count) 条回忆，腾出 \(CloudSyncSafety.formatBytes(freedTotal))"
            await library.reloadAndWait()
        }
        return (count, freedTotal, skipped, aborted)
    }

    func reclaimSingle(item: MemoryItem, library: MediaLibrary) async throws -> Int64 {
        let result = await reclaimEligible(items: [item], library: library)
        guard result.count == 1 else {
            let store = CloudSyncStore(disk: library.disk)
            let albumStore = AlbumSaveStore(disk: library.disk)
            let check = ReclaimEligibility.evaluate(
                item: item,
                record: store.load(for: item.id),
                activeUserId: auth.session?.userId,
                activeEnvironment: auth.environment,
                pendingCancellation: auth.isPendingCancellation,
                albumReceipt: try? albumStore.receipt(item.id),
                localBytes: store.localOriginalBytes(for: item)
            )
            if case .blocked(let reason) = check { throw CamError.message(reason) }
            throw CamError.message("暂无法释放该条回忆的本地空间")
        }
        return result.freedBytes
    }

    // MARK: - Cloud List Merge & On-Demand Pull

    func syncCloudMemories(library: MediaLibrary) async {
        guard !isSyncingList, let session = auth.session else { return }
        guard !isCameraGateBlocked else { return }
        let startGen = auth.sessionGeneration
        let env = auth.environment
        isSyncingList = true
        defer {
            isSyncingList = false
            refreshStorageBreakdown(for: library.items, disk: library.disk)
        }
        let api = auth.api
        let coordinator = auth.coordinator
        let store = CloudSyncStore(disk: library.disk)

        var cursorTS: Int64 = 0
        var cursorUID = ""
        var mergedAny = false
        var fetchedTotal: Int64?

        do {
            for _ in 0..<20 {
                guard !Task.isCancelled, auth.sessionGeneration == startGen else { return }
                let page = try await coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
                    try await api.post(
                        baseURL: env.recordBaseURL,
                        path: "/api/v1/arkcam/memories/list",
                        body: ArkCamMemoryListRequest(limit: 50, cursorTimestampMS: cursorTS, cursorMemoryUID: cursorUID, includeURLs: true),
                        bearerToken: token,
                        mode: .record,
                        responseType: CloudMemoryListResponse.self
                    )
                }
                if let used = page.arkcamUsedBytes { fetchedTotal = used }
                for remote in page.items ?? [] {
                    guard let uuid = UUID(uuidString: remote.memoryUID) else { continue }
                    remoteSlotURLs[uuid] = remote.slots
                    if let existingLocal = library.items.first(where: { $0.id == uuid }) {
                        // Local originals win; only refresh metadata cache if missing or same user.
                        var rec = store.load(for: uuid) ?? CloudSyncRecord(
                            userId: session.userId,
                            environment: env,
                            memoryUID: remote.memoryUID,
                            localState: .present,
                            expectedSlots: CloudSlotKind.expectedSlots(for: existingLocal).map(\.0)
                        )
                        if rec.userId == session.userId, rec.environment == env, !rec.cloudDeleted {
                            rec.cloudTotalBytes = max(rec.cloudTotalBytes, remote.totalBytes)
                            for (slotKey, slotURL) in remote.slots {
                                if let kind = CloudSlotKind(rawValue: slotKey) {
                                    var state = rec.slots[slotKey] ?? CloudSlotSyncState(
                                        slot: kind,
                                        fileName: Self.defaultFileName(for: kind, item: existingLocal),
                                        expectedSize: slotURL.size,
                                        fileModifiedAt: nil,
                                        sha256: nil,
                                        mimeType: slotURL.mimeType ?? kind.mimeType(for: "", captureKind: existingLocal.kind),
                                        fileKind: kind.fileKind(for: existingLocal.kind)
                                    )
                                    state.fileAssetUID = slotURL.fileAssetUID
                                    state.expectedSize = slotURL.size
                                    state.phase = .upserted
                                    rec.slots[slotKey] = state
                                }
                            }
                            if !rec.expectedSlots.isEmpty && rec.expectedSlots.allSatisfy({ rec.slots[$0.rawValue]?.phase == .upserted }) {
                                rec.upsertedAt = rec.upsertedAt ?? Date()
                            }
                            try? store.save(rec, for: uuid)
                            records[uuid] = rec
                        }
                    } else if let remoteItem = remote.decodeMemoryItem() {
                        // Cloud-only memory from another device or clean install.
                        var rec = CloudSyncRecord(
                            userId: session.userId,
                            environment: env,
                            memoryUID: remote.memoryUID,
                            localState: .offloaded,
                            expectedSlots: CloudSlotKind.expectedSlots(for: remoteItem).map(\.0),
                            upsertedAt: Date(),
                            cloudTotalBytes: remote.totalBytes,
                            isCloudOrigin: true
                        )
                        for (slotKey, slotURL) in remote.slots {
                            if let kind = CloudSlotKind(rawValue: slotKey) {
                                rec.slots[slotKey] = CloudSlotSyncState(
                                    slot: kind,
                                    fileName: Self.defaultFileName(for: kind, item: remoteItem),
                                    expectedSize: slotURL.size,
                                    fileModifiedAt: nil,
                                    sha256: nil,
                                    mimeType: slotURL.mimeType ?? kind.mimeType(for: "", captureKind: remoteItem.kind),
                                    fileKind: kind.fileKind(for: remoteItem.kind),
                                    fileAssetUID: slotURL.fileAssetUID,
                                    phase: .upserted
                                )
                            }
                        }
                        try? store.save(rec, for: uuid)
                        try? library.disk.save(remoteItem)
                        records[uuid] = rec
                        library.insert(remoteItem)
                        mergedAny = true
                    }
                }
                guard page.hasMore == true,
                      let nextTS = page.nextCursorTimestampMS,
                      let nextUID = page.nextCursorMemoryUID,
                      !nextUID.isEmpty else { break }
                cursorTS = nextTS
                cursorUID = nextUID
            }
            routeUnavailableMessage = nil
            if let fetchedTotal { auth.updateArkCamUsedBytes(fetchedTotal) }
            if mergedAny { await library.reloadAndWait() }
        } catch let error as JotmoAPIError {
            if case .routeUnavailable(let msg) = error {
                routeUnavailableMessage = msg
            } else if error.isAuthFailure {
                await auth.refreshAccountOverview()
            } else {
                lastSyncError = error.localizedDescription
            }
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    func refreshRemoteDetail(for item: MemoryItem) async throws -> CloudMemoryRemoteItem {
        guard let session = auth.session else { throw JotmoAPIError.unauthorized("请先绑定即我账号") }
        let env = auth.environment
        let api = auth.api
        let detail = try await auth.coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
            try await api.post(
                baseURL: env.recordBaseURL,
                path: "/api/v1/arkcam/memories/detail",
                body: ArkCamMemoryDetailRequest(memoryUID: item.id.uuidString.lowercased()),
                bearerToken: token,
                mode: .record,
                responseType: CloudMemoryRemoteItem.self
            )
        }
        remoteSlotURLs[item.id] = detail.slots
        return detail
    }

    func downloadOriginals(for item: MemoryItem, library: MediaLibrary) async throws -> MemoryItem {
        guard !downloadingIDs.contains(item.id) else { return item }
        guard let session = auth.session else { throw JotmoAPIError.unauthorized("请先绑定即我账号") }
        guard !isCameraGateBlocked else { throw CamError.message("相机取景中，已暂停原片下载") }
        if let rec = CloudSyncStore(disk: library.disk).load(for: item.id),
           rec.userId != session.userId || rec.environment != auth.environment {
            throw CamError.message("该云端回忆属于其他即我账号或环境，无法回拉")
        }
        downloadingIDs.insert(item.id)
        let task = Task<Void, Error> { [weak self] in
            guard let self else { return }
            let detail = try await self.refreshRemoteDetail(for: item)
            let store = CloudSyncStore(disk: library.disk)
            let folder = library.disk.folder(for: item.id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let expected = CloudSlotKind.expectedSlots(for: item)
            for (kind, fileName) in expected {
                try Task.checkCancellation()
                guard let remoteSlot = detail.slots[kind.rawValue],
                      let rawURL = remoteSlot.downloadURL,
                      let url = URL(string: rawURL) else {
                    continue
                }
                let destination = folder.appendingPathComponent(fileName)
                let partURL = folder.appendingPathComponent(fileName + ".part")
                defer { try? FileManager.default.removeItem(at: partURL) }
                try await self.auth.api.downloadFile(url: url, to: partURL)
                let downloadedSize = ((try? FileManager.default.attributesOfItem(atPath: partURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
                if remoteSlot.size > 0 && downloadedSize != remoteSlot.size {
                    throw CamError.message("回拉原片大小校验失败（\(fileName)）")
                }
                if let expectedSHA = store.load(for: item.id)?.slots[kind.rawValue]?.sha256, !expectedSHA.isEmpty {
                    let actualSHA = try await Task.detached(priority: .utility) {
                        try CloudSyncStore.sha256File(url: partURL)
                    }.value
                    if actualSHA != expectedSHA {
                        throw CamError.message("回拉原片校验和不一致（\(fileName)）")
                    }
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: partURL, to: destination)
            }
            if var rec = store.load(for: item.id) {
                rec.localState = .present
                rec.isCloudOrigin = false
                try store.save(rec, for: item.id)
                self.records[item.id] = rec
            }
        }
        downloadTasks[item.id] = task
        defer {
            downloadTasks.removeValue(forKey: item.id)
            downloadingIDs.remove(item.id)
            refreshStorageBreakdown(for: library.items, disk: library.disk)
        }
        try await task.value
        await library.reloadAndWait()
        return library.items.first(where: { $0.id == item.id }) ?? item
    }

    // MARK: - Cloud Delete (frees shared Jotmo storage quota)

    func deleteFromCloudAndLocal(item: MemoryItem, library: MediaLibrary) async throws -> CloudMemoryDeleteResponse {
        guard let session = auth.session else { throw JotmoAPIError.unauthorized("请先绑定即我账号") }
        let env = auth.environment
        let store = CloudSyncStore(disk: library.disk)
        if let existing = store.load(for: item.id),
           existing.userId != session.userId || existing.environment != env {
            throw CamError.message("该云端回忆属于其他即我账号或环境，已拒绝跨账号删除")
        }
        // Barrier: persist cloudDeleted before network call so concurrent backup cannot re-upload.
        if var rec = store.load(for: item.id) {
            rec.cloudDeleted = true
            rec.cloudDeletedAt = Date()
            try? store.save(rec, for: item.id)
            records[item.id] = rec
        }
        let api = auth.api
        let response = try await auth.coordinator.withValidToken(expectedUserId: session.userId) { token, _, _ in
            try await api.post(
                baseURL: env.recordBaseURL,
                path: "/api/v1/arkcam/memories/delete",
                body: ArkCamMemoryDeleteRequest(memoryUIDs: [item.id.uuidString.lowercased()]),
                bearerToken: token,
                mode: .record,
                responseType: CloudMemoryDeleteResponse.self
            )
        }
        if let used = response.usedBytes {
            auth.updateQuotaAfterDelete(recordUsedBytes: used)
        }
        records.removeValue(forKey: item.id)
        remoteSlotURLs.removeValue(forKey: item.id)
        library.removeLocal(id: item.id)
        refreshStorageBreakdown(for: library.items, disk: library.disk)
        return response
    }

    private static func defaultFileName(for kind: CloudSlotKind, item: MemoryItem) -> String {
        switch kind {
        case .rear: return item.rearFile ?? "rear.\(item.kind.fileExtension)"
        case .front: return item.frontFile ?? "front.\(item.kind.fileExtension)"
        case .rearLive: return item.rearLiveFile ?? "rear-live.mov"
        case .frontLive: return item.frontLiveFile ?? "front-live.mov"
        case .rearRaw: return item.rearRawFile ?? "rear.dng"
        case .frontRaw: return item.frontRawFile ?? "front.dng"
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ArkCam Cloud Backup") { [weak self] in
            Task { @MainActor [weak self] in
                self?.cancelActiveTransfers(reason: "后台时间已到，下次打开继续备份")
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
