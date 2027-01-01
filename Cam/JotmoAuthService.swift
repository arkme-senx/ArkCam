// PARITY_SPEC: docs/feature-parity/arkcam-cloud-storage.md
import AuthenticationServices
import Foundation
import Security

actor JotmoSessionCoordinator {
    private let api: JotmoAPIClient
    private let store: any JotmoSessionStoring
    private var environment: JotmoEnvironment
    private var session: JotmoSession?
    private var generation: Int = 0
    private var inFlightRefresh: (generation: Int, task: Task<JotmoSession, Error>)?

    init(api: JotmoAPIClient, store: any JotmoSessionStoring, environment: JotmoEnvironment) {
        self.api = api
        self.store = store
        self.environment = environment
        self.session = store.loadSession(environment: environment)
    }

    func currentEnvironment() -> JotmoEnvironment { environment }
    func currentSession() -> JotmoSession? { session }
    func currentGeneration() -> Int { generation }
    func uniqueCode() -> String { store.deviceUniqueCode() }

    func switchEnvironment(_ next: JotmoEnvironment) {
        guard next != environment else { return }
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        generation += 1
        environment = next
        session = store.loadSession(environment: next)
    }

    func commitSession(_ next: JotmoSession) throws -> Int {
        guard next.environment == environment else { throw JotmoAPIError.sessionChanged }
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        generation += 1
        try store.saveSession(next)
        session = next
        return generation
    }

    func clearSession() {
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        generation += 1
        store.deleteSession(environment: environment)
        session = nil
    }

    /// Runs an authenticated request with proactive JWT refresh and single-flight 401 retry.
    func withValidToken<T: Sendable>(
        expectedUserId: Int64? = nil,
        operation: @Sendable (String, JotmoSession, Int) async throws -> T
    ) async throws -> T {
        guard let initial = session else { throw JotmoAPIError.unauthorized("尚未绑定即我账号") }
        if let expectedUserId, initial.userId != expectedUserId { throw JotmoAPIError.sessionChanged }
        let startGen = generation

        var active = initial
        if Self.needsProactiveRefresh(token: active.accessToken) {
            active = try await refreshTokens(expectedGeneration: startGen, forceLong: false)
        }

        do {
            let value = try await operation(active.accessToken, active, startGen)
            guard generation == startGen, session?.userId == active.userId else {
                throw JotmoAPIError.sessionChanged
            }
            return value
        } catch let error as JotmoAPIError where error.isAuthFailure {
            guard generation == startGen else { throw JotmoAPIError.sessionChanged }
            let refreshed = try await refreshTokens(expectedGeneration: startGen, forceLong: false)
            let value = try await operation(refreshed.accessToken, refreshed, startGen)
            guard generation == startGen, session?.userId == refreshed.userId else {
                throw JotmoAPIError.sessionChanged
            }
            return value
        }
    }

    func refreshTokens(expectedGeneration: Int, forceLong: Bool) async throws -> JotmoSession {
        guard generation == expectedGeneration, let current = session else {
            throw JotmoAPIError.sessionChanged
        }
        if let existing = inFlightRefresh, existing.generation == expectedGeneration {
            let refreshed = try await existing.task.value
            guard generation == expectedGeneration,
                  let current = session,
                  current.userId == refreshed.userId,
                  current.environment == refreshed.environment else {
                throw JotmoAPIError.sessionChanged
            }
            return refreshed
        }

        let env = environment
        let apiClient = api
        let task = Task<JotmoSession, Error> {
            var updated = current
            if forceLong {
                let longRes = try await apiClient.postRawJSON(
                    baseURL: env.mainBaseURL,
                    path: "/api/public/v1/auth/new-long",
                    bearerToken: updated.refreshToken,
                    mode: .backend,
                    responseType: JotmoNewLongResponse.self
                )
                updated.refreshToken = longRes.refreshToken
                updated.savedAt = Date()
                try await self.persistRotatedRefreshToken(updated, expectedGeneration: expectedGeneration)
            }
            do {
                let shortRes = try await apiClient.postRawJSON(
                    baseURL: env.mainBaseURL,
                    path: "/api/public/v1/auth/new-short",
                    bearerToken: updated.refreshToken,
                    mode: .backend,
                    responseType: JotmoNewShortResponse.self
                )
                updated.accessToken = shortRes.accessToken
                updated.savedAt = Date()
                return updated
            } catch let error as JotmoAPIError where error.isAuthFailure && !forceLong {
                // One fallback attempt via new-long; persist rotated refreshToken immediately via actor guard.
                let longRes = try await apiClient.postRawJSON(
                    baseURL: env.mainBaseURL,
                    path: "/api/public/v1/auth/new-long",
                    bearerToken: updated.refreshToken,
                    mode: .backend,
                    responseType: JotmoNewLongResponse.self
                )
                updated.refreshToken = longRes.refreshToken
                updated.savedAt = Date()
                try await self.persistRotatedRefreshToken(updated, expectedGeneration: expectedGeneration)
                let shortRes = try await apiClient.postRawJSON(
                    baseURL: env.mainBaseURL,
                    path: "/api/public/v1/auth/new-short",
                    bearerToken: updated.refreshToken,
                    mode: .backend,
                    responseType: JotmoNewShortResponse.self
                )
                updated.accessToken = shortRes.accessToken
                updated.savedAt = Date()
                return updated
            }
        }
        inFlightRefresh = (expectedGeneration, task)
        do {
            let refreshed = try await task.value
            if inFlightRefresh?.generation == expectedGeneration { inFlightRefresh = nil }
            guard generation == expectedGeneration else { throw JotmoAPIError.sessionChanged }
            try store.saveSession(refreshed)
            session = refreshed
            return refreshed
        } catch {
            if inFlightRefresh?.generation == expectedGeneration { inFlightRefresh = nil }
            if let apiErr = error as? JotmoAPIError, apiErr.isAuthFailure, generation == expectedGeneration {
                store.deleteSession(environment: env)
                session = nil
                generation += 1
            }
            throw error
        }
    }

    private func persistRotatedRefreshToken(_ updated: JotmoSession, expectedGeneration: Int) throws {
        guard generation == expectedGeneration else { throw JotmoAPIError.sessionChanged }
        try store.saveSession(updated)
        session = updated
    }

    static func needsProactiveRefresh(token: String, now: Date = Date(), leeway: TimeInterval = 300) -> Bool {
        guard let exp = CloudSyncSafety.jwtExpirationDate(token: token) else { return false }
        return exp.timeIntervalSince(now) <= leeway
    }
}

@MainActor
final class JotmoAuthService: ObservableObject {
    static let shared = JotmoAuthService()

    @Published private(set) var environment: JotmoEnvironment
    @Published private(set) var session: JotmoSession?
    @Published private(set) var profile: JotmoUserProfile?
    @Published private(set) var quota: JotmoQuotaSummary?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isEmailCodeSending = false
    @Published private(set) var authError: String?
    @Published private(set) var quotaError: String?
    @Published private(set) var sessionGeneration: Int = 0
    @Published private(set) var scanTicket: JotmoAppScanStartResponse?
    @Published private(set) var scanStatus: String?

    let api: JotmoAPIClient
    let coordinator: JotmoSessionCoordinator
    private let store: any JotmoSessionStoring
    private var scanPollTask: Task<Void, Never>?

    init(
        api: JotmoAPIClient = JotmoAPIClient(),
        store: any JotmoSessionStoring = JotmoKeychainStore.shared,
        environment: JotmoEnvironment = JotmoEnvironment.resolve()
    ) {
        self.api = api
        self.store = store
        self.environment = environment
        self.coordinator = JotmoSessionCoordinator(api: api, store: store, environment: environment)
        self.session = store.loadSession(environment: environment)
    }

    var isBound: Bool { session != nil }
    var isPendingCancellation: Bool { (session?.restDaysCancel ?? 0) > 0 }

    static var isAppleSignInEntitled: Bool {
        // Provisioning check avoids crashing or displaying a dead button when entitlements omit Apple Sign In.
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let content = try? String(contentsOfFile: path, encoding: .isoLatin1) else {
            #if targetEnvironment(simulator)
            return true
            #else
            return false
            #endif
        }
        return content.contains("com.apple.developer.applesignin")
    }

    func switchEnvironment(_ next: JotmoEnvironment) async {
        cancelScanLogin()
        await coordinator.switchEnvironment(next)
        environment = next
        session = await coordinator.currentSession()
        sessionGeneration = await coordinator.currentGeneration()
        profile = nil
        quota = nil
        authError = nil
        quotaError = nil
        if session != nil { await refreshAccountOverview() }
    }

    func restoreIfNeeded() async {
        session = await coordinator.currentSession()
        sessionGeneration = await coordinator.currentGeneration()
        guard session != nil else { return }
        await refreshAccountOverview()
    }

    func refreshAccountOverview(arkcamUsedBytesOverride: Int64? = nil) async {
        guard session != nil else { return }
        let startGen = sessionGeneration
        isRefreshing = true
        defer { isRefreshing = false }
        quotaError = nil
        do {
            let existingArkcamBytes = arkcamUsedBytesOverride ?? quota?.arkcamUsedBytes
            async let profileTask = fetchUserProfile()
            async let quotaTask = fetchQuotaSummary(arkcamUsedBytes: existingArkcamBytes)
            let (loadedProfile, loadedQuota) = try await (profileTask, quotaTask)
            guard sessionGeneration == startGen else { return }
            profile = loadedProfile
            quota = loadedQuota
            session = await coordinator.currentSession()
        } catch is CancellationError {
            return
        } catch let error as JotmoAPIError where error.isAuthFailure {
            guard sessionGeneration == startGen else { return }
            await syncAfterSessionCleared(error.localizedDescription)
        } catch {
            guard sessionGeneration == startGen else { return }
            quotaError = error.localizedDescription
        }
    }

    func updateArkCamUsedBytes(_ bytes: Int64) {
        guard var current = quota else { return }
        current.arkcamUsedBytes = max(0, bytes)
        quota = current
    }

    func updateQuotaAfterDelete(recordUsedBytes: Int64) {
        guard var current = quota else { return }
        current.recordUsedBytes = max(0, recordUsedBytes)
        quota = current
    }

    // MARK: - App Scan Login

    var scanQRURL: URL? {
        guard let ticket = scanTicket?.ticket else { return nil }
        return environment.scanAuthorizeURL(ticket: ticket)
    }

    func startAppScanLogin() async {
        cancelScanLogin()
        authError = nil
        scanStatus = "generating"
        let env = environment
        let code = await coordinator.uniqueCode()
        struct StartBody: Encodable {
            let unique_code: String
            let ref: Int
            let keep_cancel: Bool
        }
        do {
            let response = try await api.post(
                baseURL: env.mainBaseURL,
                path: "/api/public/v1/auth/app-scan-login/start",
                body: StartBody(unique_code: code, ref: 0, keep_cancel: false),
                mode: .backend,
                responseType: JotmoAppScanStartResponse.self
            )
            guard CloudSyncSafety.isValidScanTicket(response.ticket) else {
                throw JotmoAPIError.invalidResponse("扫码票据格式异常")
            }
            scanTicket = response
            scanStatus = "pending"
            beginPollingScanLogin(response, environment: env)
        } catch {
            scanStatus = "failed"
            authError = error.localizedDescription
        }
    }

    private func beginPollingScanLogin(_ started: JotmoAppScanStartResponse, environment env: JotmoEnvironment) {
        scanPollTask?.cancel()
        scanPollTask = Task { [weak self] in
            struct PollBody: Encodable {
                let ticket: String
                let poll_secret: String
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard let self, self.environment == env, self.scanTicket?.ticket == started.ticket else { return }
                let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
                if nowMS >= started.expiresAt {
                    self.scanStatus = "expired"
                    self.authError = "二维码已过期，请刷新重试"
                    return
                }
                let poll: JotmoAppScanPollResponse
                do {
                    poll = try await self.api.post(
                        baseURL: env.mainBaseURL,
                        path: "/api/public/v1/auth/app-scan-login/poll",
                        body: PollBody(ticket: started.ticket, poll_secret: started.pollSecret),
                        mode: .backend,
                        responseType: JotmoAppScanPollResponse.self
                    )
                } catch is CancellationError {
                    return
                } catch {
                    // Keep polling on transient network blips until ticket expiry.
                    continue
                }
                switch poll.status {
                case "pending":
                    continue
                case "authenticated":
                    guard let access = poll.accessToken, !access.isEmpty,
                          let refresh = poll.refreshToken, !refresh.isEmpty,
                          let uid = poll.userId, uid > 0 else {
                        self.scanPollTask = nil
                        self.scanStatus = "failed"
                        self.authError = "扫码授权响应不完整，请刷新二维码重试"
                        return
                    }
                    let newSession = JotmoSession(
                        userId: uid,
                        accessToken: access,
                        refreshToken: refresh,
                        environment: env,
                        savedAt: Date(),
                        restDaysCancel: poll.restDaysCancel ?? 0
                    )
                    // Detach before finishLogin so we never cancel the very Task refreshing profile/quota.
                    self.scanPollTask = nil
                    self.scanTicket = nil
                    do {
                        try await self.finishLogin(newSession, cancelPollTask: false)
                    } catch {
                        self.scanStatus = "failed"
                        self.authError = "保存登录态失败：\(error.localizedDescription)"
                        return
                    }
                    self.scanStatus = "authenticated"
                    return
                case "expired":
                    self.scanPollTask = nil
                    self.scanStatus = "expired"
                    self.authError = "二维码已过期，请重新生成"
                    return
                case "canceled":
                    self.scanPollTask = nil
                    self.scanStatus = "canceled"
                    return
                default:
                    continue
                }
            }
        }
    }

    func cancelScanLogin() {
        scanPollTask?.cancel()
        scanPollTask = nil
        let existing = scanTicket
        let env = environment
        scanTicket = nil
        scanStatus = nil
        if let existing {
            Task {
                struct CancelBody: Encodable {
                    let ticket: String
                    let poll_secret: String
                }
                try? await api.postVoid(
                    baseURL: env.mainBaseURL,
                    path: "/api/public/v1/auth/app-scan-login/cancel",
                    body: CancelBody(ticket: existing.ticket, poll_secret: existing.pollSecret),
                    mode: .backend
                )
            }
        }
    }

    // MARK: - Email OTP Login

    func sendEmailCode(email: String) async throws {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("@") else {
            throw JotmoAPIError.invalidResponse("请输入有效邮箱地址")
        }
        isEmailCodeSending = true
        authError = nil
        defer { isEmailCodeSending = false }
        struct SendBody: Encodable { let email: String }
        try await api.postVoid(
            baseURL: environment.mainBaseURL,
            path: "/api/public/v1/auth/email-login-send-code-v2",
            body: SendBody(email: trimmed),
            mode: .backend
        )
    }

    func verifyEmailCode(email: String, code: String) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !trimmedCode.isEmpty else {
            throw JotmoAPIError.invalidResponse("请填写邮箱和验证码")
        }
        authError = nil
        struct VerifyBody: Encodable {
            let email: String
            let code: String
            let unique_code: String
            let ref: Int
            let keep_cancel: Bool
        }
        let unique = await coordinator.uniqueCode()
        let response = try await api.post(
            baseURL: environment.mainBaseURL,
            path: "/api/public/v1/auth/verify-email-code-login-v2",
            body: VerifyBody(email: trimmedEmail, code: trimmedCode, unique_code: unique, ref: 0, keep_cancel: false),
            mode: .backend,
            responseType: JotmoEmailVerifyResponse.self
        )
        guard response.ok,
              let access = response.accessToken, !access.isEmpty,
              let refresh = response.refreshToken, !refresh.isEmpty,
              let uid = response.userId, uid > 0 else {
            let msg = response.ok ? "登录响应缺少凭证" : "验证码错误或已过期"
            authError = msg
            throw JotmoAPIError.backend(code: 400, message: msg)
        }
        try await finishLogin(JotmoSession(
            userId: uid,
            accessToken: access,
            refreshToken: refresh,
            environment: environment,
            savedAt: Date(),
            restDaysCancel: response.restDaysCancel ?? 0
        ))
    }

    // MARK: - Sign in with Apple

    func signInWithApple(authorizationCode: String) async throws {
        guard !authorizationCode.isEmpty else {
            throw JotmoAPIError.invalidResponse("未获取到 Apple 授权码")
        }
        authError = nil
        struct AppleBody: Encodable {
            let code: String
            let unique_code: String
            let ref: Int
            let keep_cancel: Bool
            let is_web: Bool
        }
        let unique = await coordinator.uniqueCode()
        let response = try await api.post(
            baseURL: environment.mainBaseURL,
            path: "/api/public/v1/auth/apple-login",
            body: AppleBody(code: authorizationCode, unique_code: unique, ref: 0, keep_cancel: false, is_web: false),
            mode: .backend,
            responseType: JotmoAppleLoginResponse.self
        )
        guard !response.accessToken.isEmpty, !response.refreshToken.isEmpty, response.userId > 0 else {
            throw JotmoAPIError.invalidResponse("Apple 登录响应不完整")
        }
        try await finishLogin(JotmoSession(
            userId: response.userId,
            accessToken: response.accessToken,
            refreshToken: response.refreshToken,
            environment: environment,
            savedAt: Date(),
            restDaysCancel: response.restDaysCancel ?? 0
        ))
    }

    func signOut() async {
        cancelScanLogin()
        await coordinator.clearSession()
        session = nil
        profile = nil
        quota = nil
        authError = nil
        quotaError = nil
        sessionGeneration = await coordinator.currentGeneration()
    }

    // MARK: - Profile & Quota

    func fetchUserProfile() async throws -> JotmoUserProfile {
        let env = environment
        let apiClient = api
        let info = try await coordinator.withValidToken { token, _, _ in
            try await apiClient.get(
                baseURL: env.mainBaseURL,
                path: "/api/v1/auth/get-user-info",
                bearerToken: token,
                mode: .backend,
                responseType: JotmoUserInfoResponse.self
            )
        }
        return JotmoUserProfile(
            userId: info.userId,
            nickName: info.nickName ?? "",
            jotmoID: info.jotmoID ?? "",
            headImg: info.headImg ?? "",
            email: info.email ?? "",
            phone: info.phone ?? "",
            hasBindApple: info.hasBindApple ?? false,
            hasBindWechat: info.hasBindWechat ?? false
        )
    }

    func fetchQuotaSummary(arkcamUsedBytes: Int64?) async throws -> JotmoQuotaSummary {
        let env = environment
        let apiClient = api
        return try await coordinator.withValidToken { token, _, _ in
            async let memberTask = apiClient.postRawJSON(
                baseURL: env.mainBaseURL,
                path: "/api/v1/premium/get/member",
                bearerToken: token,
                mode: .backend,
                responseType: JotmoMemberResponse.self
            )
            async let legacyTask = apiClient.postRawJSON(
                baseURL: env.mainBaseURL,
                path: "/api/v1/premium/get/used-size",
                bearerToken: token,
                mode: .backend,
                responseType: JotmoLegacyUsedSizeResponse.self
            )
            async let recordTask = apiClient.postRawJSON(
                baseURL: env.recordBaseURL,
                path: "/api/v1/files/quota/usage",
                rawJSON: Data("{}".utf8),
                bearerToken: token,
                mode: .record,
                responseType: JotmoRecordQuotaUsageResponse.self
            )
            let (member, legacy, record) = try await (memberTask, legacyTask, recordTask)
            _ = try JotmoQuotaSummary.combineLegacyAndRecord(legacySize: legacy.size, recordUsedBytes: record.usedBytes)
            let mb = (member.fileSizeMB ?? 0) > 0 ? member.fileSizeMB! : 5120
            return JotmoQuotaSummary(
                memberType: member.memberType ?? 0,
                fileSizeMB: mb,
                quotaBytes: mb * 1024 * 1024,
                legacyUsedBytes: max(0, legacy.size),
                recordUsedBytes: max(0, record.usedBytes),
                arkcamUsedBytes: arkcamUsedBytes,
                fetchedAt: Date()
            )
        }
    }

    private func finishLogin(_ newSession: JotmoSession, cancelPollTask: Bool = true) async throws {
        if cancelPollTask {
            scanPollTask?.cancel()
            scanPollTask = nil
        }
        let gen = try await coordinator.commitSession(newSession)
        session = newSession
        sessionGeneration = gen
        profile = nil
        quota = nil
        await refreshAccountOverview()
    }

    func syncSessionFromCoordinator() async {
        await syncAfterSessionCleared("登录已过期，请重新绑定即我账号")
    }

    private func syncAfterSessionCleared(_ reason: String) async {
        session = await coordinator.currentSession()
        sessionGeneration = await coordinator.currentGeneration()
        if session == nil {
            profile = nil
            quota = nil
            authError = reason
        }
    }
}
