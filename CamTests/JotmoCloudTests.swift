import CryptoKit
import Foundation
import ImageIO
import UIKit
import XCTest
@testable import Cam

private final class InMemorySessionStore: JotmoSessionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [JotmoEnvironment: JotmoSession] = [:]
    private let code: String

    init(code: String = "arkcam-test-device") { self.code = code }

    func loadSession(environment: JotmoEnvironment) -> JotmoSession? {
        lock.lock(); defer { lock.unlock() }; return sessions[environment]
    }

    func saveSession(_ session: JotmoSession) throws {
        lock.lock(); defer { lock.unlock() }; sessions[session.environment] = session
    }

    func deleteSession(environment: JotmoEnvironment) {
        lock.lock(); defer { lock.unlock() }; sessions.removeValue(forKey: environment)
    }

    func deviceUniqueCode() -> String { code }
}

private final class MockJotmoTransport: JotmoHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: @Sendable (URLRequest, Data?) async throws -> JotmoHTTPResponse
    private(set) var recordedRequests: [(URLRequest, Data?)] = []

    init(handler: @escaping @Sendable (URLRequest, Data?) async throws -> JotmoHTTPResponse) {
        self.handler = handler
    }

    func setHandler(_ handler: @escaping @Sendable (URLRequest, Data?) async throws -> JotmoHTTPResponse) {
        lock.lock(); defer { lock.unlock() }; self.handler = handler
    }

    func send(_ request: URLRequest, body: Data?) async throws -> JotmoHTTPResponse {
        lock.lock()
        recordedRequests.append((request, body))
        let current = handler
        lock.unlock()
        return try await current(request, body)
    }

    func download(_ request: URLRequest, to destination: URL) async throws -> HTTPURLResponse {
        let res = try await send(request, body: nil)
        try res.body.write(to: destination, options: .atomic)
        return HTTPURLResponse(url: request.url!, statusCode: res.statusCode, httpVersion: nil, headerFields: res.headers)!
    }
}

final class JotmoCloudTests: XCTestCase {
    private var root: URL!
    private var disk: LibraryDisk!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("JotmoCloudTests-\(UUID().uuidString)")
        disk = LibraryDisk(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testEnvironmentResolutionDefaultsToProdAndSupportsTestOverride() {
        let suiteName = "jotmo-env-test-\(UUID())"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(JotmoEnvironment.resolve(environmentVariables: [:], defaults: defaults, isDebug: false), .prod)
        XCTAssertEqual(JotmoEnvironment.resolve(environmentVariables: ["ARKCAM_JOTMO_ENV": "test"], defaults: defaults, isDebug: false), .test)

        defaults.set("test", forKey: JotmoEnvironment.debugOverrideKey)
        XCTAssertEqual(JotmoEnvironment.resolve(environmentVariables: [:], defaults: defaults, isDebug: false), .prod)
        XCTAssertEqual(JotmoEnvironment.resolve(environmentVariables: [:], defaults: defaults, isDebug: true), .test)
        XCTAssertEqual(JotmoEnvironment.prod.scanAuthorizeURL(ticket: "abc")?.absoluteString, "https://jiwo.cc/login/desktop?ticket=abc")
        XCTAssertEqual(JotmoEnvironment.test.scanAuthorizeURL(ticket: "abc")?.absoluteString, "https://jotmo-app.senguo.me/login/desktop?ticket=abc")
    }

    func testDualEnvelopeDecodingHandlesBackend200AndRecord0AndRouteUnavailable() throws {
        struct Sample: Decodable, Equatable { let value: String }

        let backendOK = JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":200,"message":"ok","data":{"value":"hi"}}"#.utf8))
        XCTAssertEqual(try JotmoEnvelopeDecoder.decode(Sample.self, from: backendOK, mode: .backend), Sample(value: "hi"))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decode(Sample.self, from: backendOK, mode: .record))

        let recordOK = JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":0,"message":"ok","data":{"value":"ok"}}"#.utf8))
        XCTAssertEqual(try JotmoEnvelopeDecoder.decode(Sample.self, from: recordOK, mode: .record), Sample(value: "ok"))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decode(Sample.self, from: recordOK, mode: .backend))

        let authFail = JotmoHTTPResponse(statusCode: 403, headers: ["x-jotmo-auth-failure": "missing_token"], body: Data(#"{"code":403,"message":"unauthorized"}"#.utf8))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decode(Sample.self, from: authFail, mode: .record)) { error in
            XCTAssertTrue((error as? JotmoAPIError)?.isAuthFailure == true)
        }

        let notDeployed = JotmoHTTPResponse(statusCode: 404, headers: [:], body: Data("404 page not found".utf8))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decode(Sample.self, from: notDeployed, mode: .record)) { error in
            if case .routeUnavailable = (error as? JotmoAPIError) { return }
            XCTFail("Expected routeUnavailable, got \(error)")
        }

        let voidBackendAuthFail = JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":10002,"message":"expired"}"#.utf8))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decodeVoid(from: voidBackendAuthFail, mode: .backend)) { error in
            XCTAssertTrue((error as? JotmoAPIError)?.isAuthFailure == true)
        }
        let voidRaw403 = JotmoHTTPResponse(statusCode: 403, headers: [:], body: Data("forbidden".utf8))
        XCTAssertThrowsError(try JotmoEnvelopeDecoder.decodeVoid(from: voidRaw403, mode: .record)) { error in
            XCTAssertTrue((error as? JotmoAPIError)?.isAuthFailure == true)
        }
    }

    func testPrepareUploadRequestOmitsNilOptionalsForStrictDecoding() throws {
        let req = JotmoPrepareUploadRequest(
            storageScheme: nil,
            ownerNamespace: "arkcam",
            plannedSize: 1234,
            fileHash: String(repeating: "a", count: 64),
            mimeType: "image/jpeg",
            fileKind: 1,
            uploadMode: 1,
            displayName: "rear.jpg"
        )
        let data = try JSONEncoder().encode(req)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(obj["storage_scheme"])
        XCTAssertEqual(obj["owner_namespace"] as? String, "arkcam")
        XCTAssertEqual(Set(obj.keys), ["owner_namespace", "planned_size", "file_hash", "mime_type", "file_kind", "upload_mode", "display_name"])
    }

    func testSharedQuotaCalculationAndOverflowProtection() throws {
        XCTAssertEqual(try JotmoQuotaSummary.combineLegacyAndRecord(legacySize: 100, recordUsedBytes: 250), 350)
        XCTAssertThrowsError(try JotmoQuotaSummary.combineLegacyAndRecord(legacySize: -1, recordUsedBytes: 10))
        XCTAssertThrowsError(try JotmoQuotaSummary.combineLegacyAndRecord(legacySize: Int64.max, recordUsedBytes: 1))
    }

    func testSafeMediaFilenameRejectsTraversalAndUnexpectedExtensions() {
        XCTAssertTrue(CloudSyncSafety.isSafeMediaFilename("rear.jpg"))
        XCTAssertTrue(CloudSyncSafety.isSafeMediaFilename("front-live.mov"))
        XCTAssertTrue(CloudSyncSafety.isSafeMediaFilename("rear.dng"))
        XCTAssertFalse(CloudSyncSafety.isSafeMediaFilename("../rear.jpg"))
        XCTAssertFalse(CloudSyncSafety.isSafeMediaFilename("/etc/passwd.jpg"))
        XCTAssertFalse(CloudSyncSafety.isSafeMediaFilename(".hidden.jpg"))
        XCTAssertFalse(CloudSyncSafety.isSafeMediaFilename("script.sh"))
        XCTAssertFalse(CloudSyncSafety.isSafeMediaFilename("foo\\bar.jpg"))
    }

    func testLibraryDiskLoadPreservesMetadataWhenOffloadedButStillRepairsRealLoss() throws {
        // 1. Offloaded memory preserves original slots, live timings, and captureNote.
        let offloadedID = UUID()
        let offloadedItem = MemoryItem(
            id: offloadedID,
            createdAt: Date(),
            kind: .photo,
            rearFile: "rear.jpg",
            frontFile: "front.jpg",
            capturedLayout: CameraLayout(),
            captureNote: "原始拍摄备注",
            rearLiveFile: "rear-live.mov",
            frontLiveFile: "front-live.mov",
            livePhotoDuration: 2.5,
            livePhotoDisplayTime: 1.2
        )
        try disk.save(offloadedItem)
        let store = CloudSyncStore(disk: disk)
        var rec = CloudSyncRecord(userId: 11, environment: .test, memoryUID: offloadedID.uuidString.lowercased(), localState: .offloaded)
        rec.expectedSlots = [.rear, .front, .rearLive, .frontLive]
        try store.save(rec, for: offloadedID)

        // 2. Non-offloaded missing originals still trigger legacy missing-file repair.
        let damagedID = UUID()
        let damagedItem = MemoryItem(
            id: damagedID,
            createdAt: Date().addingTimeInterval(-10),
            kind: .photo,
            rearFile: "rear.jpg",
            frontFile: "front.jpg",
            capturedLayout: CameraLayout()
        )
        try disk.save(damagedItem)

        let loaded = try disk.load()
        let reloadedOffloaded = try XCTUnwrap(loaded.first { $0.id == offloadedID })
        XCTAssertEqual(reloadedOffloaded.rearFile, "rear.jpg")
        XCTAssertEqual(reloadedOffloaded.frontFile, "front.jpg")
        XCTAssertEqual(reloadedOffloaded.rearLiveFile, "rear-live.mov")
        XCTAssertEqual(reloadedOffloaded.livePhotoDuration, 2.5)
        XCTAssertEqual(reloadedOffloaded.captureNote, "原始拍摄备注")

        let reloadedDamaged = try XCTUnwrap(loaded.first { $0.id == damagedID })
        XCTAssertNil(reloadedDamaged.rearFile)
        XCTAssertNil(reloadedDamaged.frontFile)
    }

    func testReclaimEligibilityBlocksUnsafeStatesAndAllowsVerifiedUpsert() {
        let item = MemoryItem(
            id: UUID(),
            createdAt: Date(),
            kind: .photo,
            rearFile: "rear.jpg",
            frontFile: "front.jpg",
            capturedLayout: CameraLayout(),
            rearLiveFile: "rear-live.mov",
            frontLiveFile: "front-live.mov",
            albumSaveMode: .dual
        )
        func makeValidRecord() -> CloudSyncRecord {
            var rec = CloudSyncRecord(userId: 42, environment: .test, memoryUID: item.id.uuidString.lowercased(), localState: .present)
            rec.expectedSlots = [.rear, .front, .rearLive, .frontLive]
            rec.cloudTotalBytes = 5000
            for (kind, name) in CloudSlotKind.expectedSlots(for: item) {
                rec.slots[kind.rawValue] = CloudSlotSyncState(
                    slot: kind, fileName: name, expectedSize: 1250, fileModifiedAt: nil, sha256: "abc",
                    mimeType: "image/jpeg", fileKind: 1, fileAssetUID: "fa_\(kind.rawValue)", phase: .upserted
                )
            }
            return rec
        }

        // Unbound blocked
        if case .eligible = ReclaimEligibility.evaluate(item: item, record: makeValidRecord(), activeUserId: nil, activeEnvironment: .test, pendingCancellation: false, albumReceipt: AlbumSaveReceipt(phase: .saved), localBytes: 5000) {
            XCTFail("Should block unbound")
        }
        // Pending cancellation blocked
        if case .eligible = ReclaimEligibility.evaluate(item: item, record: makeValidRecord(), activeUserId: 42, activeEnvironment: .test, pendingCancellation: true, albumReceipt: AlbumSaveReceipt(phase: .saved), localBytes: 5000) {
            XCTFail("Should block pending cancellation")
        }
        // Wrong user blocked
        if case .eligible = ReclaimEligibility.evaluate(item: item, record: makeValidRecord(), activeUserId: 99, activeEnvironment: .test, pendingCancellation: false, albumReceipt: AlbumSaveReceipt(phase: .saved), localBytes: 5000) {
            XCTFail("Should block mismatched user")
        }
        // Missing Live slot blocked
        var partial = makeValidRecord()
        partial.slots.removeValue(forKey: CloudSlotKind.rearLive.rawValue)
        if case .eligible = ReclaimEligibility.evaluate(item: item, record: partial, activeUserId: 42, activeEnvironment: .test, pendingCancellation: false, albumReceipt: AlbumSaveReceipt(phase: .saved), localBytes: 5000) {
            XCTFail("Should block missing live slot")
        }
        // Album save not completed blocked
        if case .eligible = ReclaimEligibility.evaluate(item: item, record: makeValidRecord(), activeUserId: 42, activeEnvironment: .test, pendingCancellation: false, albumReceipt: AlbumSaveReceipt(phase: .writing), localBytes: 5000) {
            XCTFail("Should block unfinished album save")
        }
        // Fully verified passes
        XCTAssertEqual(
            ReclaimEligibility.evaluate(item: item, record: makeValidRecord(), activeUserId: 42, activeEnvironment: .test, pendingCancellation: false, albumReceipt: AlbumSaveReceipt(phase: .saved), localBytes: 5000),
            .eligible(bytes: 5000)
        )
    }

    func testStreamingSHA256MatchesCryptoKitAcrossMultipleChunks() throws {
        let fileURL = root.appendingPathComponent("chunked.bin")
        let data = Data(repeating: 0x5A, count: 2_300_000) // > 2 x 1 MiB buffers
        try data.write(to: fileURL)
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try CloudSyncStore.sha256File(url: fileURL), expected)
    }

    func testThumbnailGenerationAndOffloadPreserveSmallThumbnailsAndMetadata() async throws {
        let draft = try disk.createDraft(kind: .photo, layout: CameraLayout(), albumSaveMode: .dual)
        for url in [draft.rearURL, draft.frontURL] {
            UIGraphicsBeginImageContextWithOptions(CGSize(width: 800, height: 600), true, 1.0)
            UIColor.systemBlue.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 800, height: 600))
            let img = UIGraphicsGetImageFromCurrentImageContext()!
            UIGraphicsEndImageContext()
            try img.jpegData(compressionQuality: 0.95)!.write(to: url)
        }
        let item = try disk.finish(draft, rear: true, front: true)
        let store = CloudSyncStore(disk: disk)
        let thumbs = try await store.generateAndVerifyThumbnails(for: item)
        XCTAssertEqual(Set(thumbs), ["rear-thumb.jpg", "front-thumb.jpg"])

        let freed = try store.removeOriginalFilesOnly(for: item)
        XCTAssertGreaterThan(freed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.rearURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.folder.appendingPathComponent("rear-thumb.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: draft.folder.appendingPathComponent("memory.json").path))
    }

    func testSingleFlightTokenRefreshAndGenerationIsolation() async throws {
        actor Counter {
            var shortCalls = 0
            var longCalls = 0
            func incShort() -> Int { shortCalls += 1; return shortCalls }
            func incLong() -> Int { longCalls += 1; return longCalls }
            func values() -> (Int, Int) { (shortCalls, longCalls) }
        }
        let counter = Counter()
        let transport = MockJotmoTransport { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/new-short") {
                _ = await counter.incShort()
                try await Task.sleep(for: .milliseconds(80))
                let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
                if auth == "Bearer r1" {
                    return JotmoHTTPResponse(statusCode: 401, headers: [:], body: Data())
                }
                return JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":200,"data":{"access_token":"a2"}}"#.utf8))
            }
            if path.hasSuffix("/new-long") {
                _ = await counter.incLong()
                return JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":200,"data":{"refresh_token":"r2"}}"#.utf8))
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer a1" {
                return JotmoHTTPResponse(statusCode: 401, headers: [:], body: Data())
            }
            return JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":200,"data":{"ok":true}}"#.utf8))
        }
        let store = InMemorySessionStore()
        try store.saveSession(JotmoSession(userId: 11, accessToken: "a1", refreshToken: "r1", environment: .test, savedAt: Date(), restDaysCancel: 0))
        let coordinator = JotmoSessionCoordinator(api: JotmoAPIClient(transport: transport), store: store, environment: .test)

        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    struct Resp: Decodable { let ok: Bool }
                    let r = try await coordinator.withValidToken { token, _, _ in
                        try await JotmoAPIClient(transport: transport).get(
                            baseURL: JotmoEnvironment.test.mainBaseURL,
                            path: "/api/v1/test",
                            bearerToken: token,
                            mode: .backend,
                            responseType: Resp.self
                        )
                    }
                    return r.ok
                }
            }
            for try await ok in group { XCTAssertTrue(ok) }
        }
        let counts = await counter.values()
        XCTAssertEqual(counts.0, 2) // 1 failed short + 1 retried short after single new-long
        XCTAssertEqual(counts.1, 1) // single-flight new-long shared across all 5 callers
        XCTAssertEqual(store.loadSession(environment: .test)?.accessToken, "a2")
        XCTAssertEqual(store.loadSession(environment: .test)?.refreshToken, "r2")
    }

    func testCloudRemoteItemManifestDecodeSanitizesUnsafeFilenames() throws {
        let manifest = MemoryItem(
            id: UUID(),
            createdAt: Date(),
            kind: .photo,
            rearFile: "../evil.jpg",
            frontFile: "front.jpg",
            capturedLayout: CameraLayout()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifestJSON = String(data: try encoder.encode(manifest), encoding: .utf8)!
        let remote = CloudMemoryRemoteItem(
            memoryUID: manifest.id.uuidString.lowercased(),
            kind: "photo",
            captureTimestampMS: 1767225600000,
            durationSec: 0,
            isLivePhoto: false,
            totalBytes: 4096,
            memoryManifestJSON: manifestJSON,
            slots: [:]
        )
        let decoded = try XCTUnwrap(remote.decodeMemoryItem())
        XCTAssertNil(decoded.rearFile)
        XCTAssertEqual(decoded.frontFile, "front.jpg")

        let mismatched = CloudMemoryRemoteItem(
            memoryUID: UUID().uuidString.lowercased(),
            kind: "photo",
            captureTimestampMS: 1767225600000,
            durationSec: 0,
            isLivePhoto: false,
            totalBytes: 4096,
            memoryManifestJSON: manifestJSON,
            slots: [:]
        )
        XCTAssertNil(mismatched.decodeMemoryItem())
    }

    func testPresignedPutNeverForwardsBearerHeader() async throws {
        let fileURL = root.appendingPathComponent("upload.jpg")
        try Data("hello-world".utf8).write(to: fileURL)
        let transport = MockJotmoTransport { _, _ in
            JotmoHTTPResponse(statusCode: 200, headers: ["ETag": "\"etag-123\""], body: Data())
        }
        let client = JotmoAPIClient(transport: transport)
        let etag = try await client.putPresignedSlice(
            url: URL(string: "https://oss.example.com/object")!,
            headers: ["Content-Type": "image/jpeg"],
            fileURL: fileURL,
            offset: 0,
            length: 11
        )
        XCTAssertEqual(etag, "\"etag-123\"")
        let sent = try XCTUnwrap(transport.recordedRequests.first?.0)
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
    }

    func testPresignedPutRejectsInsecureHTTPAndBearerHeaders() async throws {
        let fileURL = root.appendingPathComponent("upload2.jpg")
        try Data("abc".utf8).write(to: fileURL)
        let client = JotmoAPIClient(transport: MockJotmoTransport { _, _ in
            JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data())
        })
        do {
            _ = try await client.putPresignedSlice(url: URL(string: "http://oss.example.com/x")!, headers: [:], fileURL: fileURL, offset: 0, length: 3)
            XCTFail("Expected HTTP rejection")
        } catch {}
        do {
            _ = try await client.putPresignedSlice(url: URL(string: "https://oss.example.com/x")!, headers: ["Authorization": "Bearer secret"], fileURL: fileURL, offset: 0, length: 3)
            XCTFail("Expected Bearer header rejection")
        } catch {}
    }

    func testRefreshJoinRejectsStaleGenerationAfterSignOut() async throws {
        let store = InMemorySessionStore()
        try store.saveSession(JotmoSession(userId: 11, accessToken: "a1", refreshToken: "r1", environment: .test, savedAt: Date(), restDaysCancel: 0))
        // Non-cooperative transport simulates an HTTP response arriving after signOut() cancels the task.
        let transport = MockJotmoTransport { _, _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
                    continuation.resume(returning: JotmoHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":200,"data":{"access_token":"a2"}}"#.utf8)))
                }
            }
        }
        let coordinator = JotmoSessionCoordinator(api: JotmoAPIClient(transport: transport), store: store, environment: .test)
        let gen = await coordinator.currentGeneration()
        let first = Task { try await coordinator.refreshTokens(expectedGeneration: gen, forceLong: false) }
        let joiner = Task { try await coordinator.refreshTokens(expectedGeneration: gen, forceLong: false) }
        try await Task.sleep(for: .milliseconds(30))
        await coordinator.clearSession()
        do {
            _ = try await first.value
            XCTFail("Expected sessionChanged on creator after signOut")
        } catch let error as JotmoAPIError {
            XCTAssertEqual(error, .sessionChanged)
        }
        do {
            _ = try await joiner.value
            XCTFail("Expected sessionChanged on joiner after signOut")
        } catch let error as JotmoAPIError {
            XCTAssertEqual(error, .sessionChanged)
        }
        let afterClear = await coordinator.currentSession()
        XCTAssertNil(afterClear)
    }

    @MainActor
    func testReconcileReclaimingRollsBackOrCompletesCleanly() throws {
        // Case A: originals still exist on disk -> roll back to present
        let draftA = try disk.createDraft(kind: .photo, layout: CameraLayout())
        try Data("rear".utf8).write(to: draftA.rearURL)
        try Data("front".utf8).write(to: draftA.frontURL)
        let itemA = try disk.finish(draftA, rear: true, front: true)
        var recA = CloudSyncRecord(userId: 11, environment: .test, memoryUID: itemA.id.uuidString.lowercased(), localState: .reclaiming)
        recA.expectedSlots = [.rear, .front]
        let rolledBack = JotmoCloudSyncService.reconcileReclaimingRecord(recA, item: itemA, disk: disk)
        XCTAssertEqual(rolledBack.localState, .present)

        // Case B: originals deleted and cloud proof intact -> complete to offloaded
        let draftB = try disk.createDraft(kind: .photo, layout: CameraLayout())
        let itemB = try disk.finish(draftB, rear: true, front: true)
        var recB = CloudSyncRecord(userId: 11, environment: .test, memoryUID: itemB.id.uuidString.lowercased(), localState: .reclaiming)
        recB.expectedSlots = [.rear, .front]
        recB.cloudTotalBytes = 2048
        recB.slots = [
            "rear": CloudSlotSyncState(slot: .rear, fileName: "rear.jpg", expectedSize: 1024, fileModifiedAt: nil, sha256: "h1", mimeType: "image/jpeg", fileKind: 1, fileAssetUID: "fa_1", phase: .upserted),
            "front": CloudSlotSyncState(slot: .front, fileName: "front.jpg", expectedSize: 1024, fileModifiedAt: nil, sha256: "h2", mimeType: "image/jpeg", fileKind: 1, fileAssetUID: "fa_2", phase: .upserted)
        ]
        let completed = JotmoCloudSyncService.reconcileReclaimingRecord(recB, item: itemB, disk: disk)
        XCTAssertEqual(completed.localState, .offloaded)
    }
}
