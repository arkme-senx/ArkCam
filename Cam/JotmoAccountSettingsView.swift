// PARITY_SPEC: docs/feature-parity/arkcam-cloud-storage.md
import AuthenticationServices
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct JotmoAccountSettingsView: View {
    @AppStorage("cameraLanguage") private var interfaceLanguage = "system"
    @ObservedObject var auth: JotmoAuthService
    @ObservedObject var cloud: JotmoCloudSyncService
    @ObservedObject var library: MediaLibrary

    @State private var loginTab: LoginMethod = .scan
    @State private var email = ""
    @State private var emailCode = ""
    @State private var emailCooldown = 0
    @State private var emailHint: String?
    @State private var showQRAlert = false
    @State private var qrAlertMessage = ""
    @State private var showSignOutConfirm = false
    @State private var showReclaimConfirm = false
    @State private var showAutoReclaimConfirm = false
    @State private var showActionNotice = false
    @State private var actionNoticeMessage = ""
    @State private var cooldownTask: Task<Void, Never>?
    @State private var isVerifyingEmail = false
    @State private var isSavingQR = false

    private enum LoginMethod: String, CaseIterable, Identifiable {
        case scan, email, apple
        var id: String { rawValue }
        var title: String {
            switch self {
            case .scan: "即我授权"
            case .email: "邮箱验证"
            case .apple: "Apple"
            }
        }
    }

    var body: some View {
        let _ = interfaceLanguage
        Form {
            #if DEBUG
            environmentSection
            #endif
            if auth.isBound {
                boundAccountSection
                sharedQuotaSection
                localStorageSection
                backupControlsSection
                signOutSection
            } else {
                unboundHeaderSection
                loginSection
            }
        }
        .navigationTitle(L10n.text("即我账号与云存储"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("jotmoAccountSettings")
        .task {
            cloud.reloadLocalRecords(for: library.items, disk: library.disk)
            if auth.isBound {
                await auth.refreshAccountOverview()
                await cloud.syncCloudMemories(library: library)
            } else if loginTab == .scan && auth.scanTicket == nil {
                await auth.startAppScanLogin()
            }
        }
        .onDisappear {
            cooldownTask?.cancel()
            if !auth.isBound { auth.cancelScanLogin() }
        }
        .alert(L10n.text("保存二维码"), isPresented: $showQRAlert) {
            Button(L10n.text("知道了"), role: .cancel) {}
        } message: { Text(L10n.text(qrAlertMessage)) }
        .alert(L10n.text("提示"), isPresented: $showActionNotice) {
            Button(L10n.text("知道了"), role: .cancel) {}
        } message: { Text(L10n.text(actionNoticeMessage)) }
        .confirmationDialog(L10n.text("解绑即我账号？"), isPresented: $showSignOutConfirm, titleVisibility: .visible) {
            Button(L10n.text("解绑退出"), role: .destructive) {
                cloud.cancelActiveTransfers(reason: "已解绑即我账号", clearRemoteCache: true)
                Task {
                    await auth.signOut()
                    cloud.reloadLocalRecords(for: library.items, disk: library.disk)
                }
            }
            Button(L10n.text("取消"), role: .cancel) {}
        } message: {
            Text(L10n.text("退出后仅清除登录态，本机已有照片和视频会完整保留，不会删除。"))
        }
        .confirmationDialog(
            L10n.text("释放已备份原片空间？"),
            isPresented: $showReclaimConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.text("确认释放（约 \(CloudSyncSafety.formatBytes(cloud.storageBreakdown.reclaimableBytes))）"), role: .destructive) {
                Task {
                    let res = await cloud.reclaimEligible(items: library.items, library: library)
                    if res.count > 0 {
                        actionNoticeMessage = "已释放 \(res.count) 条回忆的本地原片，腾出 \(CloudSyncSafety.formatBytes(res.freedBytes))。缩略图与云端原片已保留。"
                    } else if res.aborted {
                        actionNoticeMessage = "释放操作已暂停（相机取景中、切换账号或正在执行中），请稍后重试。"
                    } else if res.skipped > 0 {
                        actionNoticeMessage = "暂无符合安全条件的回忆可释放（须全部原片已上云，且自动存相册已完成）。"
                    } else {
                        actionNoticeMessage = "没有可释放的回忆。"
                    }
                    showActionNotice = true
                }
            }
            Button(L10n.text("取消"), role: .cancel) {}
        } message: {
            Text(L10n.text("将删除 \(cloud.storageBreakdown.reclaimableCount) 条已完整上云回忆的本机大体积原片，仅保留约 40KB 双视角缩略图与云端原片；随时可流式回看或重新回拉原片。"))
        }
        .confirmationDialog(
            L10n.text("开启自动释放 7 天前已备份原片？"),
            isPresented: $showAutoReclaimConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.text("开启自动释放")) { cloud.autoReclaimAfter7Days = true }
            Button(L10n.text("取消"), role: .cancel) { cloud.autoReclaimAfter7Days = false }
        } message: {
            Text(L10n.text("仅在全部原片已完整上云（且如开启自动存相册则已保存到相册）后，自动释放 7 天前的本地大原片并保留缩略图。"))
        }
    }

    // MARK: - Unbound Sections

    private var unboundHeaderSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: "icloud.fill")
                        .font(.title)
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.text("共用即我云存储空间")).font(.headline)
                        Text(L10n.text("普通 5GB · VIP 50GB · SVIP 100GB"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(L10n.text("绑定即我账号后，可后台备份双路原片、一键释放本机大空间，并在新设备上随时回看与按需拉回原片。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var loginSection: some View {
        Section(L10n.text("选择登录方式")) {
            Picker(L10n.text("登录方式"), selection: $loginTab) {
                ForEach(LoginMethod.allCases) { method in
                    Text(L10n.text(method.title)).tag(method)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: loginTab) { _, next in
                if next == .scan && auth.scanTicket == nil {
                    Task { await auth.startAppScanLogin() }
                } else if next != .scan {
                    auth.cancelScanLogin()
                }
            }

            switch loginTab {
            case .scan: scanLoginContent
            case .email: emailLoginContent
            case .apple: appleLoginContent
            }

            if let error = auth.authError, !error.isEmpty {
                Text(L10n.text(error))
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("jotmoAuthError")
            }
        }
    }

    @ViewBuilder
    private var scanLoginContent: some View {
        VStack(spacing: 12) {
            if let url = auth.scanQRURL, let qrImage = JotmoQRCodeRenderer.image(from: url.absoluteString) {
                Image(uiImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 176, height: 176)
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("jotmoScanQRCode")

                Text(L10n.text("使用另一台设备上的即我 App 扫码，或保存二维码后在即我「扫一扫 → 相册」识别授权。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button {
                        saveQRToPhotos(qrImage)
                    } label: {
                        Label(L10n.text("保存二维码"), systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                    .foregroundStyle(.white)
                    .disabled(isSavingQR)
                    .accessibilityIdentifier("saveJotmoQRButton")

                    Button {
                        guard CloudSyncSafety.isTrustedHTTPSURL(url),
                              url.host?.lowercased() == auth.environment.shareBaseURL.host?.lowercased() else {
                            actionNoticeMessage = "授权链接域名无效，已阻止跳转。"
                            showActionNotice = true
                            return
                        }
                        UIApplication.shared.open(url)
                    } label: {
                        Label(L10n.text("去即我授权"), systemImage: "arrow.up.forward.app")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("openJotmoAuthorizeButton")
                }

                HStack(spacing: 6) {
                    if auth.scanStatus == "pending" {
                        ProgressView().scaleEffect(0.75)
                        Text(L10n.text("等待即我 App 确认授权…")).font(.caption).foregroundStyle(.secondary)
                    } else if auth.scanStatus == "expired" {
                        Text(L10n.text("二维码已过期")).font(.caption).foregroundStyle(.orange)
                    }
                    Spacer()
                    Button(L10n.text("刷新")) {
                        Task { await auth.startAppScanLogin() }
                    }.font(.caption)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(L10n.text("正在生成授权二维码…")).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 24)
                Button(L10n.text("重新生成二维码")) {
                    Task { await auth.startAppScanLogin() }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var emailLoginContent: some View {
        VStack(spacing: 12) {
            TextField(L10n.text("输入即我绑定的邮箱"), text: $email)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("jotmoEmailField")

            HStack {
                TextField(L10n.text("验证码"), text: $emailCode)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("jotmoEmailCodeField")
                Button {
                    sendEmailCode()
                } label: {
                    Text(emailCooldown > 0 ? "\(emailCooldown)s" : L10n.text("获取验证码"))
                        .font(.subheadline)
                }
                .disabled(emailCooldown > 0 || auth.isEmailCodeSending || !email.contains("@"))
                .accessibilityIdentifier("jotmoSendEmailCodeButton")
            }

            if let emailHint {
                Text(L10n.text(emailHint)).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                submitEmailLogin()
            } label: {
                if isVerifyingEmail {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text(L10n.text("登录并绑定即我账号")).frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .foregroundStyle(.white)
            .disabled(isVerifyingEmail || email.trimmingCharacters(in: .whitespaces).isEmpty || emailCode.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityIdentifier("jotmoEmailLoginButton")
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var appleLoginContent: some View {
        VStack(spacing: 12) {
            if JotmoAuthService.isAppleSignInEntitled {
                SignInWithAppleButton(.signIn) { request in
                    request.requestedScopes = [.email, .fullName]
                } onCompletion: { result in
                    handleAppleResult(result)
                }
                .signInWithAppleButtonStyle(.white)
                .frame(height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityIdentifier("jotmoAppleSignInButton")
                Text(L10n.text("将直接登录或关联你对应的即我账号。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label(L10n.text("当前签名暂未开启 Sign in with Apple 能力"), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
                Text(L10n.text("请先使用即我扫码授权或邮箱验证码登录。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: - Bound Sections

    private var boundAccountSection: some View {
        Section(L10n.text("已绑定即我账号")) {
            HStack(spacing: 12) {
                if let urlString = auth.profile?.headImg, let url = URL(string: urlString), CloudSyncSafety.isTrustedHTTPSURL(url) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Image(systemName: "person.crop.circle.fill").foregroundStyle(.secondary)
                    }
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(auth.profile?.displayName ?? "即我用户 \(auth.session?.userId ?? 0)")
                            .font(.headline)
                        if let tier = auth.quota?.tierLabel {
                            Text(tier)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(tier == "普通" ? Color.secondary.opacity(0.25) : Color.yellow.opacity(0.25), in: Capsule())
                        }
                    }
                    let subtitle = [
                        auth.profile?.jotmoID.isEmpty == false ? "即我号 \(auth.profile!.jotmoID)" : nil,
                        auth.session.map { "UID \($0.userId)" }
                    ].compactMap { $0 }.joined(separator: " · ")
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if auth.isRefreshing { ProgressView() }
            }
            if let days = auth.session?.restDaysCancel, days > 0 {
                Label(L10n.text("该账号将于 \(days) 天后注销，已暂停自动备份与释放空间。"), systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private var sharedQuotaSection: some View {
        Section {
            if let quota = auth.quota {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L10n.text("即我共享云空间")).font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(CloudSyncSafety.formatBytes(quota.totalUsedBytes)) / \(CloudSyncSafety.formatBytes(quota.quotaBytes))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        let width = max(1, geo.size.width)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(Color.blue.opacity(0.85))
                                .frame(width: max(quota.totalUsedBytes > 0 ? 4 : 0, width * quota.usageFraction))
                            if let arkBytes = quota.arkcamUsedBytes, arkBytes > 0 {
                                Capsule()
                                    .fill(Color.green)
                                    .frame(width: max(4, width * quota.arkcamFraction))
                            }
                        }
                    }
                    .frame(height: 10)

                    HStack(spacing: 16) {
                        Label(L10n.text("即我总已用 \(CloudSyncSafety.formatBytes(quota.totalUsedBytes))"), systemImage: "circle.fill")
                            .font(.caption2).foregroundStyle(.blue)
                        if let arkBytes = quota.arkcamUsedBytes {
                            Label(L10n.text("其中 ArkCam \(CloudSyncSafety.formatBytes(arkBytes))"), systemImage: "circle.fill")
                                .font(.caption2).foregroundStyle(.green)
                        }
                        Spacer()
                        Text(L10n.text("剩余 \(CloudSyncSafety.formatBytes(quota.remainingBytes))"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(L10n.text("口径：历史文件 \(CloudSyncSafety.formatBytes(quota.legacyUsedBytes)) + 新文件账本 \(CloudSyncSafety.formatBytes(quota.recordUsedBytes))"))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            } else if let error = auth.quotaError {
                Label(L10n.text("暂时无法读取空间配额：\(error)"), systemImage: "exclamationmark.icloud")
                    .font(.footnote).foregroundStyle(.orange)
                Button(L10n.text("重试")) { Task { await auth.refreshAccountOverview() } }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(L10n.text("正在查询共享云空间…")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let unavailable = cloud.routeUnavailableMessage {
                Label(L10n.text(unavailable), systemImage: "clock.badge.exclamationmark")
                    .font(.caption).foregroundStyle(.orange)
            }
        } header: { Text(L10n.text("共享云存储空间")) }
    }

    private var localStorageSection: some View {
        Section {
            LabeledContent(L10n.text("本机原片总占用"), value: CloudSyncSafety.formatBytes(cloud.storageBreakdown.localOriginalBytes))
                .accessibilityIdentifier("localOriginalBytesLabel")
            LabeledContent(L10n.text("已备份可安全释放"), value: "\(CloudSyncSafety.formatBytes(cloud.storageBreakdown.reclaimableBytes))（\(cloud.storageBreakdown.reclaimableCount) 条）")
                .accessibilityIdentifier("reclaimableBytesLabel")
            LabeledContent(L10n.text("已释放本地（云端保留）"), value: "\(cloud.storageBreakdown.offloadedCount) 条")
            if cloud.storageBreakdown.pendingCount > 0 {
                LabeledContent(L10n.text("待备份原片"), value: "\(cloud.storageBreakdown.pendingCount) 条")
            }
            if cloud.storageBreakdown.blockedByAlbumCount > 0 {
                Text(L10n.text("另有 \(cloud.storageBreakdown.blockedByAlbumCount) 条已上云回忆等待自动保存到系统相册完成后才可释放。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                showReclaimConfirm = true
            } label: {
                HStack {
                    if cloud.isReclaiming { ProgressView() }
                    Label(L10n.text("一键释放已备份原片空间"), systemImage: "arrow.up.trash")
                }
            }
            .disabled(cloud.isReclaiming || cloud.storageBreakdown.reclaimableCount == 0)
            .accessibilityIdentifier("reclaimLocalSpaceButton")
        } header: {
            Text(L10n.text("本机存储空间"))
        } footer: {
            Text(L10n.text("仅在全部原片槽位成功上云（且如开启自动存相册则已保存）后才允许释放；释放后保留 ~40KB 双视角缩略图。"))
        }
    }

    private var backupControlsSection: some View {
        Section {
            Toggle(L10n.text("Wi-Fi 下自动备份原片到即我云空间"), isOn: $cloud.autoBackupOnWiFi)
                .tint(.green)
                .accessibilityIdentifier("autoBackupWiFiToggle")

            Toggle(L10n.text("自动释放 7 天前已备份原片"), isOn: Binding(
                get: { cloud.autoReclaimAfter7Days },
                set: { newValue in
                    if newValue { showAutoReclaimConfirm = true }
                    else { cloud.autoReclaimAfter7Days = false }
                }
            ))
            .tint(.green)
            .accessibilityIdentifier("autoReclaim7DaysToggle")

            Button {
                cloud.startBackup(items: library.items, library: library, requireWiFi: false)
            } label: {
                HStack {
                    if cloud.isBackingUp { ProgressView() }
                    Label(L10n.text(cloud.isBackingUp ? "正在备份…" : "立即备份"), systemImage: "icloud.and.arrow.up")
                }
            }
            .disabled(cloud.isBackingUp || auth.isPendingCancellation)
            .accessibilityIdentifier("backupNowButton")

            Button {
                Task {
                    await cloud.syncCloudMemories(library: library)
                    await auth.refreshAccountOverview()
                }
            } label: {
                HStack {
                    if cloud.isSyncingList { ProgressView() }
                    Label(L10n.text("同步云端回忆清单"), systemImage: "arrow.clockwise.icloud")
                }
            }
            .disabled(cloud.isSyncingList)
            .accessibilityIdentifier("syncCloudListButton")

            if !cloud.syncStatusText.isEmpty {
                Text(L10n.text(cloud.syncStatusText))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = cloud.lastSyncError, !error.isEmpty {
                Text(L10n.text(error))
                    .font(.caption).foregroundStyle(.orange)
            }
        } header: {
            Text(L10n.text("备份与同步"))
        } footer: {
            Text(L10n.text("相机取景或拍摄期间会自动暂停云端上传和下载，保障拍摄流畅与设备温控。"))
        }
    }

    private var signOutSection: some View {
        Section {
            Button(role: .destructive) {
                showSignOutConfirm = true
            } label: {
                Label(L10n.text("解绑退出即我账号"), systemImage: "rectangle.portrait.and.arrow.right")
            }
            .accessibilityIdentifier("jotmoSignOutButton")
        }
    }

    #if DEBUG
    private var environmentSection: some View {
        Section(L10n.text("调试环境")) {
            Picker(L10n.text("即我服务端环境"), selection: Binding(
                get: { auth.environment },
                set: { next in
                    UserDefaults.standard.set(next.rawValue, forKey: JotmoEnvironment.debugOverrideKey)
                    Task {
                        cloud.cancelActiveTransfers(clearRemoteCache: true)
                        await auth.switchEnvironment(next)
                        cloud.reloadLocalRecords(for: library.items, disk: library.disk)
                        if !auth.isBound && loginTab == .scan {
                            await auth.startAppScanLogin()
                        }
                    }
                }
            )) {
                ForEach(JotmoEnvironment.allCases) { env in
                    Text(env.displayName).tag(env)
                }
            }
            .accessibilityIdentifier("jotmoEnvironmentPicker")
        }
    }
    #endif

    // MARK: - Actions

    private func sendEmailCode() {
        Task {
            do {
                try await auth.sendEmailCode(email: email)
                emailHint = "验证码已发送，请查收邮箱。"
                emailCooldown = 60
                cooldownTask?.cancel()
                cooldownTask = Task {
                    while emailCooldown > 0 && !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        emailCooldown = max(0, emailCooldown - 1)
                    }
                }
            } catch {
                emailHint = error.localizedDescription
            }
        }
    }

    private func submitEmailLogin() {
        isVerifyingEmail = true
        Task {
            defer { isVerifyingEmail = false }
            do {
                try await auth.verifyEmailCode(email: email, code: emailCode)
                emailCode = ""
                cloud.reloadLocalRecords(for: library.items, disk: library.disk)
                await cloud.syncCloudMemories(library: library)
            } catch {
                emailHint = error.localizedDescription
            }
        }
    }

    private func handleAppleResult(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let codeData = credential.authorizationCode,
                  let code = String(data: codeData, encoding: .utf8),
                  !code.isEmpty else {
                actionNoticeMessage = "未获取到有效的 Apple 授权码。"
                showActionNotice = true
                return
            }
            Task {
                do {
                    try await auth.signInWithApple(authorizationCode: code)
                    cloud.reloadLocalRecords(for: library.items, disk: library.disk)
                    await cloud.syncCloudMemories(library: library)
                } catch {
                    actionNoticeMessage = error.localizedDescription
                    showActionNotice = true
                }
            }
        case .failure(let error):
            if (error as NSError).code == ASAuthorizationError.canceled.rawValue { return }
            actionNoticeMessage = error.localizedDescription
            showActionNotice = true
        }
    }

    private func saveQRToPhotos(_ image: UIImage) {
        guard !isSavingQR else { return }
        isSavingQR = true
        QRPhotoSaver.shared.save(image) { error in
            isSavingQR = false
            if let error {
                qrAlertMessage = "保存失败：\(error.localizedDescription)"
            } else {
                qrAlertMessage = "二维码已保存到系统相册。请打开即我 App「扫一扫 → 相册」选择该二维码即可完成绑定。"
            }
            showQRAlert = true
        }
    }
}

private enum JotmoQRCodeRenderer {
    private static let context = CIContext()

    static func image(from string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

private final class QRPhotoSaver: NSObject {
    static let shared = QRPhotoSaver()
    private var completion: ((Error?) -> Void)?

    func save(_ image: UIImage, completion: @escaping (Error?) -> Void) {
        self.completion = completion
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(done(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func done(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer?) {
        let callback = completion
        completion = nil
        DispatchQueue.main.async { callback?(error) }
    }
}
