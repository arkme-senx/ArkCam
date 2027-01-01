import Foundation

enum JotmoEnvironment: String, Codable, CaseIterable, Identifiable, Sendable {
    case prod
    case test

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .prod: "正式环境 (PROD)"
        case .test: "测试环境 (TEST)"
        }
    }

    var mainBaseURL: URL {
        URL(string: self == .prod ? "https://api.jotmo.cc" : "https://jotmo.senguo.me")!
    }

    var recordBaseURL: URL {
        URL(string: self == .prod ? "https://record.jotmo.cc" : "https://jotmo-record.senguo.me")!
    }

    var shareBaseURL: URL {
        URL(string: self == .prod ? "https://jiwo.cc" : "https://jotmo-app.senguo.me")!
    }

    func scanAuthorizeURL(ticket: String) -> URL? {
        var components = URLComponents(url: shareBaseURL.appendingPathComponent("login/desktop"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "ticket", value: ticket)]
        return components?.url
    }

    static let debugOverrideKey = "jotmoCloudEnvOverride"

    static func resolve(
        environmentVariables: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        isDebug: Bool = {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }()
    ) -> JotmoEnvironment {
        if let raw = environmentVariables["ARKCAM_JOTMO_ENV"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let env = JotmoEnvironment(rawValue: raw) {
            return env
        }
        if isDebug,
           let override = defaults.string(forKey: debugOverrideKey),
           let env = JotmoEnvironment(rawValue: override) {
            return env
        }
        return .prod
    }
}

struct JotmoSession: Codable, Equatable, Sendable {
    var userId: Int64
    var accessToken: String
    var refreshToken: String
    var environment: JotmoEnvironment
    var savedAt: Date
    var restDaysCancel: Int

    var isPendingCancellation: Bool { restDaysCancel > 0 }
}

struct JotmoUserProfile: Codable, Equatable, Sendable {
    var userId: Int64
    var nickName: String
    var jotmoID: String
    var headImg: String
    var email: String
    var phone: String
    var hasBindApple: Bool
    var hasBindWechat: Bool

    var displayName: String {
        let trimmed = nickName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if !jotmoID.isEmpty { return jotmoID }
        if !email.isEmpty { return email }
        if !phone.isEmpty { return phone }
        return "ID \(userId)"
    }
}

struct JotmoQuotaSummary: Codable, Equatable, Sendable {
    var memberType: Int
    var fileSizeMB: Int64
    var quotaBytes: Int64
    var legacyUsedBytes: Int64
    var recordUsedBytes: Int64
    var arkcamUsedBytes: Int64?
    var fetchedAt: Date

    var totalUsedBytes: Int64 {
        let (sum, overflow) = legacyUsedBytes.addingReportingOverflow(recordUsedBytes)
        return overflow ? Int64.max : max(0, sum)
    }

    var remainingBytes: Int64 {
        max(0, quotaBytes - totalUsedBytes)
    }

    var usageFraction: Double {
        guard quotaBytes > 0 else { return 0 }
        return min(1, max(0, Double(totalUsedBytes) / Double(quotaBytes)))
    }

    var arkcamFraction: Double {
        guard quotaBytes > 0, let arkcamUsedBytes else { return 0 }
        return min(1, max(0, Double(max(0, arkcamUsedBytes)) / Double(quotaBytes)))
    }

    var tierLabel: String {
        switch memberType {
        case 2: "SVIP"
        case 1: "VIP"
        default: "普通"
        }
    }

    static func combineLegacyAndRecord(legacySize: Int64, recordUsedBytes: Int64) throws -> Int64 {
        guard legacySize >= 0, recordUsedBytes >= 0 else {
            throw JotmoAPIError.invalidResponse("配额数值异常")
        }
        let (sum, overflow) = legacySize.addingReportingOverflow(recordUsedBytes)
        guard !overflow else {
            throw JotmoAPIError.invalidResponse("配额数值溢出")
        }
        return sum
    }
}

enum CloudSlotKind: String, Codable, CaseIterable, Sendable {
    case rear
    case front
    case rearLive = "rear_live"
    case frontLive = "front_live"
    case rearRaw = "rear_raw"
    case frontRaw = "front_raw"

    var fileKind: Int {
        switch self {
        case .rear, .front:
            return 1 // Overridden to 3 when MemoryItem.kind == .video
        case .rearLive, .frontLive:
            return 3
        case .rearRaw, .frontRaw:
            return 4
        }
    }

    func fileKind(for captureKind: CaptureKind) -> Int {
        switch self {
        case .rear, .front:
            return captureKind == .video ? 3 : 1
        case .rearLive, .frontLive:
            return 3
        case .rearRaw, .frontRaw:
            return 4
        }
    }

    func mimeType(for fileName: String, captureKind: CaptureKind) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "heic", "heif": return "image/heic"
        case "dng": return "image/x-adobe-dng"
        case "mov": return "video/quicktime"
        case "mp4": return "video/mp4"
        default:
            switch self {
            case .rear, .front: return captureKind == .video ? "video/quicktime" : "image/jpeg"
            case .rearLive, .frontLive: return "video/quicktime"
            case .rearRaw, .frontRaw: return "application/octet-stream"
            }
        }
    }

    static func expectedSlots(for item: MemoryItem) -> [(CloudSlotKind, String)] {
        var result: [(CloudSlotKind, String)] = []
        if let f = item.rearFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.rear, f)) }
        if let f = item.frontFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.front, f)) }
        if let f = item.rearLiveFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.rearLive, f)) }
        if let f = item.frontLiveFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.frontLive, f)) }
        if let f = item.rearRawFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.rearRaw, f)) }
        if let f = item.frontRawFile, CloudSyncSafety.isSafeMediaFilename(f) { result.append((.frontRaw, f)) }
        return result
    }
}

enum CloudSlotPhase: String, Codable, Equatable, Sendable {
    case pending
    case hashing
    case uploading
    case processing
    case ready
    case upserted
}

struct CloudMultipartPart: Codable, Equatable, Sendable {
    var partNumber: Int32
    var etag: String

    enum CodingKeys: String, CodingKey {
        case partNumber = "part_number"
        case etag
    }
}

struct CloudSlotSyncState: Codable, Equatable, Sendable {
    var slot: CloudSlotKind
    var fileName: String
    var expectedSize: Int64
    var fileModifiedAt: Double?
    var sha256: String?
    var mimeType: String
    var fileKind: Int
    var uploadSessionUID: String?
    var storageScheme: String?
    var storageKey: String?
    var storageETag: String?
    var uploadMode: Int?
    var multipartPartSize: Int64?
    var multipartPartCount: Int?
    var multipartParts: [CloudMultipartPart] = []
    var fileAssetUID: String?
    var phase: CloudSlotPhase = .pending
    var retryAfterMS: Int?
    var lastError: String?
}

enum CloudLocalMediaState: String, Codable, Equatable, Sendable {
    case present
    case reclaiming
    case offloaded
}

struct CloudSyncRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var userId: Int64
    var environment: JotmoEnvironment
    var memoryUID: String
    var localState: CloudLocalMediaState = .present
    var expectedSlots: [CloudSlotKind] = []
    var slots: [String: CloudSlotSyncState] = [:]
    var upsertedAt: Date?
    var cloudTotalBytes: Int64 = 0
    var cloudDeleted: Bool = false
    var cloudDeletedAt: Date?
    var offloadIntentAt: Date?
    var offloadedAt: Date?
    var offloadFreedBytes: Int64 = 0
    var thumbFiles: [String] = []
    var lastSyncedManifestHash: String?
    var lastError: String?
    var isCloudOrigin: Bool = false

    var isFullyUpserted: Bool {
        guard !cloudDeleted, !expectedSlots.isEmpty, cloudTotalBytes > 0 else { return false }
        return expectedSlots.allSatisfy { kind in
            guard let slot = slots[kind.rawValue] else { return false }
            return slot.phase == .upserted
                && !(slot.fileAssetUID ?? "").isEmpty
                && slot.expectedSize > 0
        }
    }

    func assetUID(for kind: CloudSlotKind) -> String? {
        slots[kind.rawValue]?.fileAssetUID
    }
}

enum CloudSyncBadgeState: Equatable, Sendable {
    case localOnly
    case pendingUpload
    case uploading
    case processing
    case backedUp
    case offloaded
    case cloudOnly
    case cloudDeleted
    case error(String)

    var title: String {
        switch self {
        case .localOnly: "仅本地"
        case .pendingUpload: "待备份"
        case .uploading: "上传中"
        case .processing: "云端处理中"
        case .backedUp: "已上云"
        case .offloaded: "已释放本地"
        case .cloudOnly: "仅在云端"
        case .cloudDeleted: "云端已删"
        case .error: "备份异常"
        }
    }

    var symbol: String {
        switch self {
        case .localOnly: "iphone"
        case .pendingUpload: "icloud.and.arrow.up"
        case .uploading, .processing: "arrow.triangle.2.circlepath.icloud"
        case .backedUp: "checkmark.icloud.fill"
        case .offloaded, .cloudOnly: "icloud.fill"
        case .cloudDeleted: "icloud.slash"
        case .error: "exclamationmark.icloud"
        }
    }

    var showsInLibrary: Bool {
        switch self {
        case .localOnly: false
        default: true
        }
    }
}

struct CloudStorageBreakdown: Equatable, Sendable {
    var localOriginalBytes: Int64 = 0
    var reclaimableBytes: Int64 = 0
    var reclaimableCount: Int = 0
    var backedUpCount: Int = 0
    var offloadedCount: Int = 0
    var pendingCount: Int = 0
    var blockedByAlbumCount: Int = 0
}

enum CloudSyncSafety {
    static let maxDirectPutBytes: Int64 = 8 * 1024 * 1024
    static let multipartChunkBytes: Int64 = 8 * 1024 * 1024
    static let minTicketLength = 43

    static func isSafeMediaFilename(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == name,
              !trimmed.hasPrefix("."),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else { return false }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "heic", "heif", "dng", "mov", "mp4"].contains(ext)
    }

    static func isValidScanTicket(_ ticket: String) -> Bool {
        ticket.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil
    }

    static func isTrustedHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return true
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowedUnits = [.useGB, .useMB, .useKB, .useBytes]
        formatter.includesUnit = true
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func jwtExpirationDate(token: String) -> Date? {
        let segments = token.split(separator: ".")
        guard segments.count >= 2 else { return nil }
        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (json["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}

enum ReclaimEligibility: Equatable, Sendable {
    case eligible(bytes: Int64)
    case blocked(reason: String)

    static func evaluate(
        item: MemoryItem,
        record: CloudSyncRecord?,
        activeUserId: Int64?,
        activeEnvironment: JotmoEnvironment,
        pendingCancellation: Bool,
        albumReceipt: AlbumSaveReceipt?,
        localBytes: Int64,
        allowUnverifiedAlbumOverride: Bool = false
    ) -> ReclaimEligibility {
        guard let activeUserId, activeUserId > 0 else {
            return .blocked(reason: "请先绑定即我账号")
        }
        guard !pendingCancellation else {
            return .blocked(reason: "账号处于注销冷静期，已禁止释放本地原片")
        }
        guard let record else {
            return .blocked(reason: "尚未备份到即我云端")
        }
        guard record.userId == activeUserId, record.environment == activeEnvironment else {
            return .blocked(reason: "该备份属于其他即我账号或环境")
        }
        guard !record.cloudDeleted else {
            return .blocked(reason: "云端备份已删除")
        }
        guard record.localState == .present else {
            return .blocked(reason: "本地原片已释放")
        }
        let expected = CloudSlotKind.expectedSlots(for: item)
        guard !expected.isEmpty else {
            return .blocked(reason: "无可释放的本地原片")
        }
        // Every original slot belonging to this memory must be present in the cloud proof.
        guard Set(record.expectedSlots) == Set(expected.map(\.0)) else {
            return .blocked(reason: "云端槽位清单与本地原片不一致")
        }
        for (slotKind, fileName) in expected {
            guard let slot = record.slots[slotKind.rawValue] else {
                return .blocked(reason: "缺少槽位备份记录：\(slotKind.rawValue)")
            }
            guard slot.fileName == fileName,
                  slot.phase == .upserted,
                  let uid = slot.fileAssetUID, !uid.isEmpty,
                  slot.expectedSize > 0 else {
                return .blocked(reason: "原片槽位尚未完成上云：\(slotKind.rawValue)")
            }
        }
        guard record.cloudTotalBytes > 0 else {
            return .blocked(reason: "云端文件大小未校验")
        }
        if item.albumSaveMode != nil, albumReceipt?.phase != .saved, !allowUnverifiedAlbumOverride {
            return .blocked(reason: "等待自动保存到系统相册完成")
        }
        return .eligible(bytes: max(0, localBytes))
    }
}

// MARK: - Remote DTOs (strictly matched to Go handlers)

struct JotmoAppScanStartResponse: Decodable, Sendable {
    let ticket: String
    let pollSecret: String
    let expiresAt: Int64

    enum CodingKeys: String, CodingKey {
        case ticket
        case pollSecret = "poll_secret"
        case expiresAt = "expires_at"
    }
}

struct JotmoAppScanPollResponse: Decodable, Sendable {
    let status: String
    let accessToken: String?
    let refreshToken: String?
    let userId: Int64?
    let restDaysCancel: Int?

    enum CodingKeys: String, CodingKey {
        case status
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case userId = "user_id"
        case restDaysCancel = "rest_days_cancel"
    }
}

struct JotmoEmailVerifyResponse: Decodable, Sendable {
    let ok: Bool
    let accessToken: String?
    let refreshToken: String?
    let userId: Int64?
    let restDaysCancel: Int?

    enum CodingKeys: String, CodingKey {
        case ok
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case userId = "user_id"
        case restDaysCancel = "rest_days_cancel"
    }
}

struct JotmoAppleLoginResponse: Decodable, Sendable {
    let accessToken: String
    let refreshToken: String
    let userId: Int64
    let restDaysCancel: Int?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case userId = "user_id"
        case restDaysCancel = "rest_days_cancel"
    }
}

struct JotmoNewShortResponse: Decodable, Sendable {
    let accessToken: String
    enum CodingKeys: String, CodingKey { case accessToken = "access_token" }
}

struct JotmoNewLongResponse: Decodable, Sendable {
    let refreshToken: String
    enum CodingKeys: String, CodingKey { case refreshToken = "refresh_token" }
}

struct JotmoUserInfoResponse: Decodable, Sendable {
    let userId: Int64
    let nickName: String?
    let jotmoID: String?
    let headImg: String?
    let email: String?
    let phone: String?
    let hasBindApple: Bool?
    let hasBindWechat: Bool?

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case nickName = "nick_name"
        case jotmoID = "jotmo_id"
        case headImg = "head_img"
        case email
        case phone
        case hasBindApple = "has_bind_apple"
        case hasBindWechat = "has_bind_wechat"
    }
}

struct JotmoMemberResponse: Decodable, Sendable {
    let memberType: Int?
    let fileSizeMB: Int64?

    enum CodingKeys: String, CodingKey {
        case memberType = "member_type"
        case fileSizeMB = "file_size_mb"
    }
}

struct JotmoLegacyUsedSizeResponse: Decodable, Sendable {
    let size: Int64
}

struct JotmoRecordQuotaUsageResponse: Decodable, Sendable {
    let usedBytes: Int64
    enum CodingKeys: String, CodingKey { case usedBytes = "used_bytes" }
}

struct JotmoMultipartPartSignDTO: Decodable, Sendable {
    let partNumber: Int32
    let uploadURL: String
    let uploadHeaders: [String: String]?
    let allowUntil: Int64

    enum CodingKeys: String, CodingKey {
        case partNumber = "part_number"
        case uploadURL = "upload_url"
        case uploadHeaders = "upload_headers"
        case allowUntil = "allow_until"
    }
}

struct JotmoPrepareUploadRequest: Encodable, Sendable {
    let storageScheme: String?
    let ownerNamespace: String?
    let plannedSize: Int64
    let fileHash: String
    let mimeType: String
    let fileKind: Int
    let uploadMode: Int
    let displayName: String

    enum CodingKeys: String, CodingKey {
        case storageScheme = "storage_scheme"
        case ownerNamespace = "owner_namespace"
        case plannedSize = "planned_size"
        case fileHash = "file_hash"
        case mimeType = "mime_type"
        case fileKind = "file_kind"
        case uploadMode = "upload_mode"
        case displayName = "display_name"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(storageScheme, forKey: .storageScheme)
        try c.encodeIfPresent(ownerNamespace, forKey: .ownerNamespace)
        try c.encode(plannedSize, forKey: .plannedSize)
        try c.encode(fileHash, forKey: .fileHash)
        try c.encode(mimeType, forKey: .mimeType)
        try c.encode(fileKind, forKey: .fileKind)
        try c.encode(uploadMode, forKey: .uploadMode)
        try c.encode(displayName, forKey: .displayName)
    }
}

struct JotmoPrepareUploadResponse: Decodable, Sendable {
    let storageScheme: String?
    let uploadSessionUID: String
    let storageKey: String
    let allowUntil: Int64
    let uploadURL: String?
    let uploadHeaders: [String: String]?
    let quotaReserved: Int64?
    let uploadMode: Int
    let multipartUploadID: String?
    let multipartPartSize: Int64?
    let multipartPartCount: Int?
    let multipartParts: [JotmoMultipartPartSignDTO]?

    enum CodingKeys: String, CodingKey {
        case storageScheme = "storage_scheme"
        case uploadSessionUID = "upload_session_uid"
        case storageKey = "storage_key"
        case allowUntil = "allow_until"
        case uploadURL = "upload_url"
        case uploadHeaders = "upload_headers"
        case quotaReserved = "quota_reserved"
        case uploadMode = "upload_mode"
        case multipartUploadID = "multipart_upload_id"
        case multipartPartSize = "multipart_part_size"
        case multipartPartCount = "multipart_part_count"
        case multipartParts = "multipart_parts"
    }
}

struct JotmoSignPartsRequest: Encodable, Sendable {
    let uploadSessionUID: String
    let partNumbers: [Int32]

    enum CodingKeys: String, CodingKey {
        case uploadSessionUID = "upload_session_uid"
        case partNumbers = "part_numbers"
    }
}

struct JotmoSignPartsResponse: Decodable, Sendable {
    let uploadSessionUID: String
    let parts: [JotmoMultipartPartSignDTO]?

    enum CodingKeys: String, CodingKey {
        case uploadSessionUID = "upload_session_uid"
        case parts
    }
}

struct JotmoCompleteUploadRequest: Encodable, Sendable {
    let allowProcessing: Bool
    let uploadSessionUID: String
    let uploadedSize: Int64
    let storageETag: String
    let multipartParts: [CloudMultipartPart]

    enum CodingKeys: String, CodingKey {
        case allowProcessing = "allow_processing"
        case uploadSessionUID = "upload_session_uid"
        case uploadedSize = "uploaded_size"
        case storageETag = "storage_etag"
        case multipartParts = "multipart_parts"
    }
}

struct JotmoCompleteUploadResponse: Decodable, Sendable {
    let completionStatus: String?
    let uploadSessionUID: String?
    let retryAfterMS: Int?
    let fileAssetUID: String?
    let storageScheme: String?
    let storageKey: String?
    let size: Int64?
    let mimeType: String?
    let fileKind: Int?
    let status: Int?

    enum CodingKeys: String, CodingKey {
        case completionStatus = "completion_status"
        case uploadSessionUID = "upload_session_uid"
        case retryAfterMS = "retry_after_ms"
        case fileAssetUID = "file_asset_uid"
        case storageScheme = "storage_scheme"
        case storageKey = "storage_key"
        case size
        case mimeType = "mime_type"
        case fileKind = "file_kind"
        case status
    }
}

struct ArkCamMemorySlotsInput: Encodable, Sendable {
    let rear: String
    let front: String
    let rearLive: String
    let frontLive: String
    let rearRaw: String
    let frontRaw: String

    enum CodingKeys: String, CodingKey {
        case rear, front
        case rearLive = "rear_live"
        case frontLive = "front_live"
        case rearRaw = "rear_raw"
        case frontRaw = "front_raw"
    }
}

struct ArkCamMemoryUpsertRequest: Encodable, Sendable {
    let memoryUID: String
    let kind: String
    let captureTimestampMS: Int64
    let durationSec: Double
    let isLivePhoto: Bool
    let memoryManifestJSON: String
    let slots: ArkCamMemorySlotsInput

    enum CodingKeys: String, CodingKey {
        case memoryUID = "memory_uid"
        case kind
        case captureTimestampMS = "capture_timestamp_ms"
        case durationSec = "duration_sec"
        case isLivePhoto = "is_live_photo"
        case memoryManifestJSON = "memory_manifest_json"
        case slots
    }
}

struct ArkCamMemoryUpsertResponse: Decodable, Sendable {
    let memoryUID: String
    let totalBytes: Int64
    let updatedAtMS: Int64?

    enum CodingKeys: String, CodingKey {
        case memoryUID = "memory_uid"
        case totalBytes = "total_bytes"
        case updatedAtMS = "updated_at_ms"
    }
}

struct ArkCamMemoryListRequest: Encodable, Sendable {
    let limit: Int
    let cursorTimestampMS: Int64
    let cursorMemoryUID: String
    let includeURLs: Bool

    enum CodingKeys: String, CodingKey {
        case limit
        case cursorTimestampMS = "cursor_timestamp_ms"
        case cursorMemoryUID = "cursor_memory_uid"
        case includeURLs = "include_urls"
    }
}

struct CloudMemorySlotURL: Codable, Equatable, Sendable {
    let fileAssetUID: String
    let size: Int64
    let mimeType: String?
    let downloadURL: String?
    let previewURL: String?
    let expiresAt: Int64?

    enum CodingKeys: String, CodingKey {
        case fileAssetUID = "file_asset_uid"
        case size
        case mimeType = "mime_type"
        case downloadURL = "download_url"
        case previewURL = "preview_url"
        case expiresAt = "expires_at"
    }
}

struct CloudMemoryRemoteItem: Codable, Equatable, Sendable {
    let memoryUID: String
    let kind: String
    let captureTimestampMS: Int64
    let durationSec: Double?
    let isLivePhoto: Bool?
    let totalBytes: Int64
    let memoryManifestJSON: String?
    let slots: [String: CloudMemorySlotURL]

    enum CodingKeys: String, CodingKey {
        case memoryUID = "memory_uid"
        case kind
        case captureTimestampMS = "capture_timestamp_ms"
        case durationSec = "duration_sec"
        case isLivePhoto = "is_live_photo"
        case totalBytes = "total_bytes"
        case memoryManifestJSON = "memory_manifest_json"
        case slots
    }

    func decodeMemoryItem() -> MemoryItem? {
        guard let expectedUUID = UUID(uuidString: memoryUID),
              let manifest = memoryManifestJSON,
              let data = manifest.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var item = try? decoder.decode(MemoryItem.self, from: data),
              item.id == expectedUUID else { return nil }
        // Guard against unsafe filenames in cross-device manifests.
        if let f = item.rearFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.rearFile = nil }
        if let f = item.frontFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.frontFile = nil }
        if let f = item.rearLiveFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.rearLiveFile = nil }
        if let f = item.frontLiveFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.frontLiveFile = nil }
        if let f = item.rearRawFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.rearRawFile = nil }
        if let f = item.frontRawFile, !CloudSyncSafety.isSafeMediaFilename(f) { item.frontRawFile = nil }
        return item
    }
}

struct CloudMemoryListResponse: Decodable, Sendable {
    let items: [CloudMemoryRemoteItem]?
    let nextCursorTimestampMS: Int64?
    let nextCursorMemoryUID: String?
    let hasMore: Bool?
    let arkcamUsedBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursorTimestampMS = "next_cursor_timestamp_ms"
        case nextCursorMemoryUID = "next_cursor_memory_uid"
        case hasMore = "has_more"
        case arkcamUsedBytes = "arkcam_used_bytes"
    }
}

struct ArkCamMemoryDetailRequest: Encodable, Sendable {
    let memoryUID: String
    enum CodingKeys: String, CodingKey { case memoryUID = "memory_uid" }
}

struct ArkCamMemoryDeleteRequest: Encodable, Sendable {
    let memoryUIDs: [String]
    enum CodingKeys: String, CodingKey { case memoryUIDs = "memory_uids" }
}

struct CloudMemoryDeleteResponse: Decodable, Sendable {
    let deletedCount: Int
    let freedBytes: Int64
    let usedBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case deletedCount = "deleted_count"
        case freedBytes = "freed_bytes"
        case usedBytes = "used_bytes"
    }
}
