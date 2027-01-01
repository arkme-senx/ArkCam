import XCTest
import AVFoundation
import UIKit
import CoreLocation
@testable import Cam

final class ThermalOptimizationTests: XCTestCase {
    @MainActor
    func testLocationPauseRejectsLateUpdatesAndRetainsCaptureFallback() {
        let provider = CaptureMetadataProvider()
        let service = CaptureLocationService(provider: provider)
        let manager = CLLocationManager()
        let first = CLLocation(latitude: 31.2, longitude: 121.4)
        let later = CLLocation(latitude: 32.2, longitude: 122.4)
        service.start()
        service.locationManager(manager, didUpdateLocations: [first])
        service.stop()
        service.locationManager(manager, didUpdateLocations: [later])
        XCTAssertEqual(provider.snapshot(cameras: []).location?.latitude, first.coordinate.latitude)
        service.start()
        service.locationManager(manager, didUpdateLocations: [later])
        XCTAssertEqual(service.latestLocation?.latitude, later.coordinate.latitude)
        service.setEnabled(false)
        XCTAssertNil(provider.snapshot(cameras: []).location)
        service.stop()
    }

    func testLivePreferenceDoesNotStartVideoModeOrQuickTakeBuffer() {
        for requested in [false, true] {
            for running in [false, true] {
                XCTAssertFalse(CaptureWorkPolicy.liveBuffer(requested: requested, running: running,
                    videoMode: true, hasVideoFormat: false, recording: false))
                XCTAssertFalse(CaptureWorkPolicy.liveBuffer(requested: requested, running: running,
                    videoMode: false, hasVideoFormat: true, recording: false))
                XCTAssertFalse(CaptureWorkPolicy.liveBuffer(requested: requested, running: running,
                    videoMode: false, hasVideoFormat: false, recording: true))
            }
        }
        XCTAssertTrue(CaptureWorkPolicy.liveBuffer(requested: true, running: true,
            videoMode: false, hasVideoFormat: false, recording: false))
    }

    func testWarmIdleCadenceRestoresSelectedVideoRateAtStart() {
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 60, pressure: .normal, videoMode: true, recording: false), 30)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 30, pressure: .normal, videoMode: false, recording: false), 30)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 30, pressure: .fair, videoMode: false, recording: false), 20)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 30, pressure: .serious, videoMode: false, recording: false), 15)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 60, pressure: .fair, videoMode: true, recording: true), 60)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 24, pressure: .normal, videoMode: true, recording: false), 24)
        XCTAssertEqual(CaptureWorkPolicy.frameRate(requested: 60, pressure: .critical, videoMode: true, recording: true), 12)
        // Every pressure tier divides both 60 Hz (iPhone 15) and 120 Hz screens cleanly.
        for level in [CameraPressureLevel.normal, .fair, .serious, .critical, .shutdown] {
            let fps = Int(CameraLoadPolicy.plan(level: level, causes: []).frameRate)
            XCTAssertEqual(60 % fps, 0, "60 Hz pulldown-free divisor required for \(level)")
            XCTAssertEqual(120 % fps, 0, "120 Hz pulldown-free divisor required for \(level)")
        }
    }

    func testStillPhotoPreviewDisablesVideoLookaheadStabilizationUntilNeeded() {
        XCTAssertFalse(CameraStabilizationPolicy.requiresVideoStabilization(
            stabilizationEnabled: true, videoMode: false, liveBufferingEnabled: false, recording: false))
        XCTAssertTrue(CameraStabilizationPolicy.requiresVideoStabilization(
            stabilizationEnabled: true, videoMode: false, liveBufferingEnabled: true, recording: false))
        XCTAssertTrue(CameraStabilizationPolicy.requiresVideoStabilization(
            stabilizationEnabled: true, videoMode: true, liveBufferingEnabled: false, recording: false))
        XCTAssertTrue(CameraStabilizationPolicy.requiresVideoStabilization(
            stabilizationEnabled: true, videoMode: false, liveBufferingEnabled: false, recording: true))
        XCTAssertFalse(CameraStabilizationPolicy.requiresVideoStabilization(
            stabilizationEnabled: false, videoMode: true, liveBufferingEnabled: true, recording: true))
    }

    func testPreviewDisplayCadenceUsesAnAccumulatedDeadline() {
        func count(source: Int, target: Double) -> Int {
            var cadence = PreviewDisplayCadence()
            var result = 0
            for index in 0..<(source * 1) {
                let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(source))
                if cadence.shouldAttempt(at: time, targetFrameRate: target) {
                    cadence.didEnqueue(at: time)
                    result += 1
                }
            }
            return result
        }

        XCTAssertEqual(count(source: 30, target: 24), 24)
        XCTAssertEqual(count(source: 60, target: 24), 24)
        XCTAssertEqual(count(source: 24, target: 24), 24)
    }

    func testPreviewDisplayCadenceHandlesBackpressureRewindsAndRateChanges() {
        var cadence = PreviewDisplayCadence()
        let first = CMTime(value: 0, timescale: 600)
        let next = CMTime(value: 30, timescale: 600)
        XCTAssertTrue(cadence.shouldAttempt(at: first, targetFrameRate: 24))
        // A rejected enqueue must not consume the first display deadline.
        XCTAssertTrue(cadence.shouldAttempt(at: next, targetFrameRate: 24))
        cadence.didEnqueue(at: next)
        XCTAssertFalse(cadence.shouldAttempt(at: next, targetFrameRate: 24))

        let rewound = CMTime(value: 10, timescale: 600)
        XCTAssertTrue(cadence.shouldAttempt(at: rewound, targetFrameRate: 24))
        cadence.didEnqueue(at: rewound)
        let changedRate = CMTime(value: 20, timescale: 600)
        XCTAssertTrue(cadence.shouldAttempt(at: changedRate, targetFrameRate: 20))
        cadence.didEnqueue(at: changedRate)
        XCTAssertFalse(cadence.shouldAttempt(at: changedRate, targetFrameRate: 20))
    }

    func testExportSchedulingProtectsCaptureAndResumesOutsideCamera() {
        func allowed(_ thermal: ProcessInfo.ThermalState, _ pressure: CameraPressureLevel,
                     visible: Bool = true, capturing: Bool = false, heavy: Bool = true) -> Bool {
            CaptureWorkPolicy.albumExport(energy: .init(thermal: thermal), pressure: pressure,
                cameraVisible: visible, capturing: capturing, heavy: heavy)
        }
        XCTAssertFalse(allowed(.nominal, .normal, capturing: true))
        XCTAssertFalse(allowed(.serious, .normal, visible: false))
        XCTAssertFalse(allowed(.fair, .normal))
        XCTAssertFalse(allowed(.nominal, .serious))
        XCTAssertFalse(allowed(.fair, .normal, heavy: false))
        // Heavy video/Live/48MP composites must wait until the dual-camera
        // viewfinder leaves screen, while normal 12MP photos may save quietly.
        XCTAssertFalse(allowed(.nominal, .normal, visible: true, heavy: true))
        XCTAssertTrue(allowed(.nominal, .normal, visible: true, heavy: false))
        XCTAssertTrue(allowed(.nominal, .normal, visible: false, heavy: true))
        XCTAssertTrue(allowed(.fair, .normal, visible: false, heavy: true))
        XCTAssertTrue(allowed(.nominal, .serious, visible: false))
    }

    func testPrimaryExportKeepsBothSourcesWhenPrimaryChanges() throws {
        var item = MemoryItem(id: UUID(), createdAt: Date(), kind: .video,
                              capturedLayout: CameraLayout())
        XCTAssertEqual(MediaExporter.requiredCameras(item, mode: .primary), [false])
        item.layoutMoments = [.init(seconds: 1, layout: CameraLayout(frontIsPrimary: true))]
        XCTAssertEqual(MediaExporter.requiredCameras(item, mode: .primary), [false, true])
        item.layoutOverride = CameraLayout(frontIsPrimary: true)
        XCTAssertEqual(MediaExporter.requiredCameras(item, mode: .primary), [true])
        XCTAssertEqual(MediaExporter.requiredCameras(item, mode: .dual), [false, true])
    }

    func testPrimaryVideoRecipeDoesNotReadAnUnusedOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("front.mov")
        try await DebugFixtures.writeMovie(to: source, front: true, seconds: 1)
        let item = MemoryItem(id: UUID(), createdAt: Date(), kind: .video,
            rearFile: "missing.mov", frontFile: "front.mov", capturedLayout: CameraLayout(frontIsPrimary: true))
        let recipe = try await MediaExporter.videoRecipe(item: item,
            rearURL: root.appendingPathComponent("missing.mov"), frontURL: source, mode: .primary)
        let tracks = try await recipe.composition.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let instruction = try XCTUnwrap(recipe.videoComposition.instructions.first as? PairCompositionInstruction)
        XCTAssertEqual(instruction.requiredSourceTrackIDs?.count, 1)
        let output = root.appendingPathComponent("export.mov")
        try await MediaExporter.makeVideo(item: item, rearURL: root.appendingPathComponent("missing.mov"),
            frontURL: source, outputURL: output, mode: .primary)
        let readable = await MediaLibrary.isReadableMovie(output)
        XCTAssertTrue(readable)
    }

    func testLiveRecipePreservesDynamicSourceSizeAndCadence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("live.mov")
        try await DebugFixtures.writeMovie(to: source, front: false, seconds: 1)
        let item = MemoryItem(id: UUID(), createdAt: Date(), kind: .photo,
            capturedLayout: CameraLayout(singleCamera: true), rearLiveFile: "live.mov")
        let recipe = try await MediaExporter.videoRecipe(item: item, rearURL: source, frontURL: source)
        XCTAssertEqual(recipe.videoComposition.renderSize, CGSize(width: 270, height: 360))
        XCTAssertEqual(recipe.videoComposition.frameDuration.seconds, 1.0 / 30, accuracy: 0.001)
        XCTAssertEqual(MediaExporter.liveRenderSize(source: CGSize(width: 540, height: 720), aspect: 0.75),
                       CGSize(width: 540, height: 720))
    }

    func testLowCadenceLiveExportDoesNotInventFramesOrPixels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        try await DebugFixtures.writeMovie(to: source, front: false, seconds: 2)
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        reader.add(output); XCTAssertTrue(reader.startReading())
        var frames: [(CVPixelBuffer, CMTime)] = [], index = 0
        while let sample = output.copyNextSampleBuffer() {
            if index % 3 == 0 {
                frames.append((try XCTUnwrap(CMSampleBufferGetImageBuffer(sample)),
                               CMSampleBufferGetPresentationTimeStamp(sample)))
            }
            index += 1
        }
        XCTAssertEqual(reader.status, .completed)
        let rear = root.appendingPathComponent("rear.mov"), front = root.appendingPathComponent("front.mov")
        _ = try RawLivePhotoWriter.write(rearFrames: frames, frontFrames: frames,
            audio: [], audioSettings: nil, shutterTime: CMTime(seconds: 1, preferredTimescale: 600),
            rearURL: rear, frontURL: front)
        let item = MemoryItem(id: UUID(), createdAt: Date(), kind: .photo,
            capturedLayout: CameraLayout(), rearLiveFile: "rear.mov", frontLiveFile: "front.mov")
        let merged = root.appendingPathComponent("merged.mov")
        try await MediaExporter.makeVideo(item: item, rearURL: rear, frontURL: front, outputURL: merged)
        let exported = AVURLAsset(url: merged)
        let exportedTracks = try await exported.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(exportedTracks.first)
        let fps = try await track.load(.nominalFrameRate), size = try await track.load(.naturalSize)
        XCTAssertEqual(fps, 10, accuracy: 0.5)
        XCTAssertEqual(size, CGSize(width: 270, height: 360))
        let decoder = try AVAssetReader(asset: exported)
        let decoded = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        decoder.add(decoded); XCTAssertTrue(decoder.startReading())
        var count = 0
        while decoded.copyNextSampleBuffer() != nil { count += 1 }
        XCTAssertEqual(decoder.status, .completed)
        XCTAssertEqual(count, frames.count, accuracy: 1)
    }

    func testThumbnailCacheSharesResultsAndInvalidatesChangedFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try DebugFixtures.image(front: false).jpegData(compressionQuality: 0.9)!.write(to: url)
        let cache = ThumbnailCache()
        let first = await cache.image(url: url, kind: .photo, maximumPixelSize: 160)
        let repeated = await cache.image(url: url, kind: .photo, maximumPixelSize: 160)
        XCTAssertNotNil(first); XCTAssertTrue(first === repeated)
        try DebugFixtures.image(front: true).jpegData(compressionQuality: 0.9)!.write(to: url)
        let changed = await cache.image(url: url, kind: .photo, maximumPixelSize: 160)
        XCTAssertNotNil(changed); XCTAssertFalse(first === changed)
        let detail = await cache.image(url: url, kind: .photo, maximumPixelSize: 4096)
        XCTAssertGreaterThan(detail?.size.width ?? 0, first?.size.width ?? 0)
    }

    func testThumbnailCachePersistsAcrossColdInstancesAndInvalidatesOnRewrite() async throws {
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: movie) }
        try await DebugFixtures.writeMovie(to: movie, front: false, seconds: 1, width: 270, height: 480)
        let warm = ThumbnailCache()
        let first = await warm.image(url: movie, kind: .video, maximumPixelSize: 240)
        XCTAssertNotNil(first)
        let warmDecodes = await warm.sourceDecodeCount
        let warmDiskHits = await warm.diskHitCount
        XCTAssertEqual(warmDecodes, 1)
        XCTAssertEqual(warmDiskHits, 0)

        // A cold instance has an empty NSCache and must hit the persistent disk thumbnail
        // without opening AVAssetImageGenerator on the source movie.
        let cold = ThumbnailCache()
        let fromDisk = await cold.image(url: movie, kind: .video, maximumPixelSize: 240)
        XCTAssertNotNil(fromDisk)
        let coldDiskHits = await cold.diskHitCount
        let coldDecodesBeforeRewrite = await cold.sourceDecodeCount
        XCTAssertEqual(coldDiskHits, 1)
        XCTAssertEqual(coldDecodesBeforeRewrite, 0)
        XCTAssertEqual(fromDisk?.cgImage?.width, first?.cgImage?.width)
        XCTAssertEqual(fromDisk?.cgImage?.height, first?.cgImage?.height)

        // Rewriting the movie at the exact same URL changes its fstatat signature
        // and must invalidate the stale disk entry and decode the new dimensions.
        try FileManager.default.removeItem(at: movie)
        try await DebugFixtures.writeMovie(to: movie, front: true, seconds: 1, width: 480, height: 270)
        let afterRewrite = await cold.image(url: movie, kind: .video, maximumPixelSize: 240)
        XCTAssertNotNil(afterRewrite)
        let coldDecodesAfterRewrite = await cold.sourceDecodeCount
        XCTAssertEqual(coldDecodesAfterRewrite, 1)
        XCTAssertGreaterThan(afterRewrite?.cgImage?.width ?? 0, afterRewrite?.cgImage?.height ?? 0)
    }

    func testPressureStepRecoveryClearsTargetWhenInterruptedAndStepsToNormal() {
        var machine = CameraPressureRecoveryState()
        XCTAssertEqual(machine.evaluate(current: .critical), .applyImmediate(.critical))
        XCTAssertEqual(machine.applied, .critical)

        // Cool-down schedules only one step (critical -> serious).
        XCTAssertEqual(machine.evaluate(current: .normal), .scheduleRecovery(target: .serious))
        XCTAssertEqual(machine.evaluate(current: .normal), .none, "Duplicate cool-down while pending is coalesced")

        // Timer fires right as pressure rebounded to .critical: target must clear
        // so a subsequent drop to .normal is NOT stuck forever!
        let aborted = machine.timerFired(target: .serious, current: .critical, wantsRunning: true)
        XCTAssertNil(aborted.applied)
        XCTAssertFalse(aborted.scheduleNext)
        XCTAssertNil(machine.recoveryTarget)

        // Pressure drops again -> must schedule .serious again instead of stalling!
        XCTAssertEqual(machine.evaluate(current: .normal), .scheduleRecovery(target: .serious))
        let step1 = machine.timerFired(target: .serious, current: .normal, wantsRunning: true)
        XCTAssertEqual(step1.applied, .serious)
        XCTAssertTrue(step1.scheduleNext)

        XCTAssertEqual(machine.evaluate(current: .normal), .scheduleRecovery(target: .fair))
        let step2 = machine.timerFired(target: .fair, current: .normal, wantsRunning: true)
        XCTAssertEqual(step2.applied, .fair)
        XCTAssertTrue(step2.scheduleNext)

        XCTAssertEqual(machine.evaluate(current: .normal), .scheduleRecovery(target: .normal))
        let step3 = machine.timerFired(target: .normal, current: .normal, wantsRunning: true)
        XCTAssertEqual(step3.applied, .normal)
        XCTAssertFalse(step3.scheduleNext)
        XCTAssertEqual(machine.applied, .normal)
    }

    @MainActor
    func testBackgroundDrainAcquiresTaskBeforeBudgetCheckAndChainsMultipleHeavyItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("saver-\(UUID().uuidString)")
        let disk = try LibraryDisk(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        var first = MemoryItem(id: UUID(), createdAt: Date(timeIntervalSinceNow: -10), kind: .video,
                               rearFile: "r1.mov", frontFile: "f1.mov", capturedLayout: CameraLayout())
        first.albumSaveMode = .dual
        var second = MemoryItem(id: UUID(), createdAt: Date(timeIntervalSinceNow: -5), kind: .video,
                                rearFile: "r2.mov", frontFile: "f2.mov", capturedLayout: CameraLayout())
        second.albumSaveMode = .dual
        for id in [first.id, second.id] {
            try FileManager.default.createDirectory(at: disk.folder(for: id), withIntermediateDirectories: true)
        }

        var isBackgrounded = false
        var activeTask = false
        var beginCalls = 0
        var endCalls = 0
        var simulatedPostBeginBudget: TimeInterval = 28
        var exportedOrder: [UUID] = []

        let saver = AutoAlbumSaver()
        saver.photoAuthorizationProvider = { .authorized }
        saver.backgroundRuntime = BackgroundSaveRuntime(
            isBackgrounded: { isBackgrounded },
            // Simulate iOS returning 0 remaining time BEFORE beginBackgroundTask is held.
            remainingTime: { activeTask ? simulatedPostBeginBudget : 0 },
            beginTask: { _ in
                if !activeTask {
                    activeTask = true
                    beginCalls += 1
                }
                return true
            },
            endTask: {
                if activeTask {
                    activeTask = false
                    endCalls += 1
                }
            }
        )
        saver.exportHandler = { item, targetDisk, _, _ in
            try await Task.sleep(for: .milliseconds(25))
            try AlbumSaveStore(disk: targetDisk).write(AlbumSaveReceipt(phase: .saved, assetIdentifiers: ["ok-\(item.id)"]), for: item.id)
            await MainActor.run { exportedOrder.append(item.id) }
        }

        // 1. While dual-camera viewfinder is visible, heavy items must defer with the explicit reason.
        saver.update(items: [first, second], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .nominal, lowPower: false), pressure: .normal,
                     cameraVisible: true, capturing: false, backgroundWorkAllowed: true)
        for _ in 0..<40 where saver.state(for: first) == .unknown {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(saver.state(for: first), .waiting("离开取景或进入回忆后继续保存"))
        XCTAssertTrue(exportedOrder.isEmpty)

        // Lightweight still photos deferred by low power or fair thermal/pressure in viewfinder also report exact reasons.
        var lightPhoto = MemoryItem(id: UUID(), createdAt: Date(), kind: .photo,
                                    rearFile: "p1.jpg", frontFile: "p2.jpg", capturedLayout: CameraLayout())
        lightPhoto.albumSaveMode = .dual
        try FileManager.default.createDirectory(at: disk.folder(for: lightPhoto.id), withIntermediateDirectories: true)
        saver.update(items: [lightPhoto], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .nominal, lowPower: true), pressure: .normal,
                     cameraVisible: true, capturing: false, backgroundWorkAllowed: true)
        for _ in 0..<40 where saver.state(for: lightPhoto) == .unknown {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(saver.state(for: lightPhoto), .waiting("低电量模式：进入回忆继续保存"))
        saver.update(items: [lightPhoto], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .fair, lowPower: false), pressure: .normal,
                     cameraVisible: true, capturing: false, backgroundWorkAllowed: true)
        XCTAssertEqual(saver.state(for: lightPhoto), .waiting("等待降温"))
        saver.update(items: [lightPhoto], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .nominal, lowPower: false), pressure: .fair,
                     cameraVisible: true, capturing: false, backgroundWorkAllowed: true)
        XCTAssertEqual(saver.state(for: lightPhoto), .waiting("等待相机负载降低"))

        // 2. App enters background (camera paused -> cameraVisible=false): must acquire
        // UIBackgroundTask BEFORE reading remainingTime, chain both heavy items under
        // a SINGLE continuous task, and release once empty.
        isBackgrounded = true
        saver.update(items: [first, second], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .nominal, lowPower: false), pressure: .normal,
                     cameraVisible: false, capturing: false, backgroundWorkAllowed: true)
        await saver.waitForAutomaticSaves()
        for _ in 0..<40 where exportedOrder.count < 2 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(exportedOrder, [first.id, second.id])
        XCTAssertEqual(beginCalls, 1, "Sequential heavy exports must share one continuous UIBackgroundTask")
        XCTAssertEqual(endCalls, 1)
        XCTAssertFalse(activeTask)

        // 3. When remaining background budget drops below 10s, new heavy exports must wait cleanly.
        var third = MemoryItem(id: UUID(), createdAt: Date(), kind: .video,
                               rearFile: "r3.mov", frontFile: "f3.mov", capturedLayout: CameraLayout())
        third.albumSaveMode = .dual
        try FileManager.default.createDirectory(at: disk.folder(for: third.id), withIntermediateDirectories: true)
        simulatedPostBeginBudget = 6
        saver.update(items: [first, second, third], disk: disk, canWork: true, locked: false,
                     energy: .init(thermal: .nominal, lowPower: false), pressure: .normal,
                     cameraVisible: false, capturing: false, backgroundWorkAllowed: true)
        for _ in 0..<30 where saver.state(for: third) == .unknown {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(exportedOrder.contains(third.id))
        XCTAssertFalse(activeTask, "Insufficient budget abort must release the temporary UIBackgroundTask")
    }

    func testDiskThumbnailPruningReclaimsOldestFilesToTargetBudget() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let oldFile = folder.appendingPathComponent("old.jpg")
        let midFile = folder.appendingPathComponent("mid.jpg")
        let newFile = folder.appendingPathComponent("new.jpg")
        let chunk = Data(repeating: 0x42, count: 40_000)
        for (index, url) in [oldFile, midFile, newFile].enumerated() {
            try chunk.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 60))],
                ofItemAtPath: url.path)
        }
        ThumbnailCache.pruneDiskCache(in: folder, maximumBytes: 100_000, targetBytes: 50_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: midFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newFile.path))
    }
}
