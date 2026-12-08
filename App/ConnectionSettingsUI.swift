import ChatCore
import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

@MainActor
struct PhoneConnectionGate: View {
    let title: LocalizedStringKey
    let symbol: String
    let entry: PhoneWorkspaceEntry
    let workspace: NativeWorkspace
    let openVerifiedInbox: () -> Void
    @Environment(\.scenePhase) private var scene

    private var headline: LocalizedStringKey {
        entry == .inboxUnavailable ? "暂时无法打开收件箱" : "先连接你的微信"
    }

    private var showsRestore: Bool {
        guard workspace.savedOnDevice, workspace.logoutRecord == nil, !workspace.prefersSavedDeviceApproval else { return false }
        switch workspace.phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    private var showsDeviceApproval: Bool {
        guard workspace.offersSavedDeviceApproval else { return false }
        switch workspace.phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    var body: some View {
        ScrollView {
            ContentUnavailableView {
                Label(headline, systemImage: symbol)
            } description: {
                VStack(spacing: 9) {
                    Text(workspace.connectionTitle).font(.subheadline.weight(.semibold))
                    if entry == .inboxUnavailable {
                        if workspace.inbox?.storageDatabaseMissing == true {
                            Text("本机收件箱数据库缺失。已保留旧版副本，不会用过时的同步进度自动恢复。")
                        } else if workspace.inbox?.storageSpaceShortage == true {
                            Text("iPhone 存储空间不足，暂时无法打开收件箱。请释放空间后重试，旧记录不会被删除。")
                        } else {
                            Text("微信已连接，但这台 iPhone 上的收件箱暂不可用。重试不会删除记录。")
                        }
                    } else if workspace.prefersSavedDeviceApproval {
                        Text("当前会话已失效，可以请求另一台设备确认，无需重新扫码。")
                    } else if showsRestore || workspace.phase == .resuming {
                        Text("这台 iPhone 的授权仍保留。网络恢复后可以继续连接，无需电脑驻留。")
                    } else {
                        Text("消息和通讯录只显示你明确授权的账户。此页面不会自动登录。")
                    }
                    if case .failed = workspace.phase, let diagnostic = workspace.connectionDiagnosticCode {
                        Text(verbatim: diagnostic).monospaced().textSelection(.enabled)
                    }
                }
            } actions: {
                VStack(spacing: 12) {
                    if entry == .inboxUnavailable {
                        Button {
                            guard scene == .active, workspace.phase == .connected, !workspace.syncing else { return }
                            Task { await workspace.refresh() }
                        } label: {
                            if workspace.syncing { ProgressView("正在同步") }
                            else { Label("重试打开收件箱", systemImage: "arrow.clockwise") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(scene != .active || workspace.syncing)
                    } else {
                        if showsRestore {
                            NavigationLink {
                                AuthorizedSessionPanel(workspace: workspace, onInboxOpened: openVerifiedInbox,
                                                       initialSignIn: .restore)
                            } label: {
                                Label("恢复本机授权", systemImage: "arrow.clockwise.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(scene != .active || !workspace.canRestoreFromForeground)
                        } else if workspace.vaultBusy {
                            ProgressView("正在检查本机授权").font(.footnote)
                        }
                        if showsDeviceApproval {
                            NavigationLink {
                                AuthorizedSessionPanel(workspace: workspace, onInboxOpened: openVerifiedInbox,
                                                       initialSignIn: .savedDevice)
                            } label: {
                                Label("请求其他设备确认", systemImage: "checkmark.shield")
                            }
                            .buttonStyle(.bordered)
                            .disabled(scene != .active || !workspace.canRequestSavedDeviceApproval)
                        }
                    }
                    NavigationLink {
                        AuthorizedSessionPanel(workspace: workspace, onInboxOpened: openVerifiedInbox)
                    } label: {
                        Label("打开授权连接", systemImage: "person.badge.shield.checkmark")
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
            }
            .padding(.top, 28)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(title)
    }
}

@MainActor
struct AuthorizedSessionPanel: View {
    let workspace: NativeWorkspace
    var onInboxOpened: (() -> Void)? = nil
    enum InitialSignIn { case restore, savedDevice }
    var initialSignIn: InitialSignIn? = nil
    @State private var initialSignInStarted = false
    @State private var explicitRestore: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var allowsPairingLAN = false
    @State private var scannerIP = ""
    @State private var qrRenewals = 0
    @State private var confirmRemember = false
    @State private var confirmForget = false
    @State private var confirmLogout = false
    @State private var logoutSelection: UUID?
    @State private var confirmingAccount = false
    @State private var authPanelVisible = false
    @State private var pairingFailure: PairingFailure?

    private struct PairingFailure {
        let message: String
        var accountHint: String? = nil
        var diagnostic: String? = nil
    }

    var body: some View {
        List {
            Section {
                Label(workspace.connectionTitle, systemImage: "person.badge.shield.checkmark")
                    .font(.headline)
                if let failure = pairingFailure {
                    VStack(alignment: .leading, spacing: 8) {
                        if failure.message != workspace.phase.title {
                            Label(failure.message, systemImage: "exclamationmark.circle")
                        }
                        if let diagnostic = failure.diagnostic {
                            LabeledContent("诊断代码") {
                                Text(verbatim: diagnostic).monospaced().textSelection(.enabled)
                            }
                        }
                        if let hint = failure.accountHint {
                            LabeledContent("扫码账号的实际标识") {
                                Text(verbatim: hint).monospaced().textSelection(.enabled)
                            }
                            Text("扫码账号不是原账号。请用原账号重新扫码；不会覆盖原授权和聊天记录。要连接其他账号，请到「直连账号」添加。")
                                .font(.footnote)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                if pairingFailure?.diagnostic == nil, case .failed = workspace.phase,
                   let diagnostic = workspace.connectionDiagnosticCode {
                    LabeledContent("诊断代码") {
                        Text(verbatim: diagnostic).monospaced().textSelection(.enabled)
                    }
                }
                switch workspace.phase {
                case .idle, .failed:
                    if workspace.offersSavedDeviceApproval {
                        Button {
                            pairingFailure = nil
                            Task { await workspace.requestSavedDeviceApproval() }
                        } label: {
                            Label("请求其他设备确认", systemImage: "checkmark.shield")
                        }
                        .disabled(scenePhase != .active || !workspace.canRequestSavedDeviceApproval)
                    }
                    if workspace.savedOnDevice, workspace.logoutRecord == nil, !workspace.prefersSavedDeviceApproval {
                        Button {
                            pairingFailure = nil
                            explicitRestore?.cancel()
                            explicitRestore = Task { await workspace.resume(userInitiated: true) }
                        } label: {
                            Label("恢复本机授权", systemImage: "arrow.clockwise.circle")
                        }
                        .disabled(scenePhase != .active || !workspace.canRestoreFromForeground)
                    }
                    if workspace.canRequestPairing {
                        Picker("未扫码到期后换码", selection: $qrRenewals) {
                            Text("不自动换码").tag(0)
                            ForEach(1...NativePairingWindow.maxRenewals, id: \.self) { count in
                                Text(AppLanguage.text("auth.qr.renewal.count", defaultValue: "\(count) 次")).tag(count)
                            }
                        }
                        Toggle("允许本次局域网确认", isOn: $allowsPairingLAN)
                        if allowsPairingLAN {
                            TextField("扫码设备的 Wi-Fi IPv4 地址", text: $scannerIP)
                                .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            if let peer = lanCandidate {
                                LabeledContent("这台 iPhone", value: peer.local)
                            }
                            Text("请使用可信的同一 Wi-Fi。可在扫码设备的 Wi-Fi 详情中查看 IP；只有微信要求额外确认时才启用临时接收。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Button(workspace.savedOnDevice ? AppLanguage.text("改用扫码授权") : AppLanguage.text("请求授权扫码")) {
                            guard scenePhase == .active else { return }
                            let peer = allowsPairingLAN ? lanCandidate : nil
                            guard !allowsPairingLAN || peer != nil else { return }
                            pairingFailure = nil
                            let renewals = qrRenewals
                            Task { await workspace.begin(lan: peer, qrRenewals: renewals, startedOnPhone: true) }
                        }
                        .disabled(scenePhase != .active || workspace.vaultBusy || (allowsPairingLAN && lanCandidate == nil))
                    } else if !workspace.savedOnDevice, !workspace.vaultBusy {
                        Button("检查本机授权") { Task { await workspace.readRememberedLogin() } }
                            .disabled(scenePhase != .active)
                    }
                case .requesting, .finishing, .resuming, .loggingOut, .closing:
                    ProgressView(workspace.connectionTitle)
                case .waiting, .scanned:
                    if workspace.phase == .waiting {
                        Text("用另一台已登录同一账号的设备打开微信扫一扫。").font(.subheadline)
                    } else if workspace.pairingUsesSavedDevice {
                        Label("请在另一台已登录同一账号的设备上打开微信并确认登录", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        Label("请在扫码设备上确认登录", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                        if workspace.pairingLANStatus == "waiting_for_phone" {
                            Text("正在等指定扫码设备完成局域网确认。").font(.footnote).foregroundStyle(.secondary)
                        } else if workspace.pairingLANStatus == "token_sent" {
                            Text("已回应扫码设备，正在等待微信服务端确认。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    pairingCountdown
                case .approved:
                    LabeledContent("将核对的账号", value: workspace.account)
                    pairingCountdown
                    ProgressView("正在核对并打开账号…")
                case .connected:
                    LabeledContent("当前微信账号", value: workspace.accountDisplayName)
                    if workspace.accountDisplayName != workspace.account {
                        LabeledContent("账号标识", value: workspace.account)
                    }
                    Button {
                        Task { await workspace.refresh() }
                    } label: {
                        if workspace.syncing { ProgressView("正在同步") }
                        else { Label("同步此账户", systemImage: "arrow.clockwise") }
                    }
                    .disabled(workspace.syncing)
                    if let state = workspace.receptionState {
                        Label(state.title, systemImage: state == .listening ? "wave.3.right" : "arrow.clockwise")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let diagnostic = workspace.receiveDiagnostic {
                        DisclosureGroup("高级诊断") {
                            LabeledContent("诊断代码") { Text(verbatim: diagnostic).monospaced() }
                        }
                    }
                }
                switch workspace.phase {
                case .requesting, .waiting, .scanned, .approved, .finishing, .resuming, .connected:
                    if workspace.pairingUsesSavedDevice {
                        Button("取消本次确认", role: .cancel) { workspace.cancelPairingIfActive() }
                    } else {
                        Button("断开授权连接", role: .destructive) { workspace.close() }
                    }
                default: EmptyView()
                }
            } footer: {
                Text(workspace.isPhoneDirectSetup
                     ? AppLanguage.text("自动恢复受支持的微信连接。仅在没有可用授权时，需要另一台已登录同一账号的设备扫码。")
                     : AppLanguage.text("只连接构建时预先批准的服务，不会自动重连。"))
            }

            if workspace.phase == .connected {
                Section {
                    Button("退出微信登录", role: .destructive) {
                        logoutSelection = workspace.logoutSelection()
                        confirmLogout = logoutSelection != nil
                    }
                    .disabled(!workspace.canLogout)
                } footer: {
                    Text("向微信提交退出请求，而不只是断开本机网络。聊天记录会保留。")
                }
            }
            if let result = workspace.logoutRecord,
               workspace.phase != .connected && workspace.phase != .loggingOut {
                Section("上次退出") {
                    Label(result.title, systemImage: result.outcome == .confirmed ? "checkmark.circle" : "info.circle")
                    if !result.credentialsCleared {
                        Text("本机恢复已禁用。若钥匙串记录未清除，可在下方删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            switch workspace.phase {
            case .idle, .failed, .connected:
                if workspace.phase == .connected || workspace.savedOnDevice ||
                    workspace.logoutRecord?.credentialsCleared == false || workspace.vaultMessage != nil {
                    Section("本机授权") {
                        if workspace.isPhoneDirectSetup, workspace.savedOnDevice {
                            Label("已保存到本机钥匙串", systemImage: "key.fill")
                            Text("凭据仅保存在这台 iPhone。重新打开时会自动恢复；退出微信登录会清除凭据。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if workspace.phase == .connected && (!workspace.isPhoneDirectSetup || !workspace.savedOnDevice) {
                            Button {
                                if workspace.isPhoneDirectSetup { Task { await workspace.rememberLogin() } }
                                else { confirmRemember = true }
                            } label: {
                                Label(workspace.isPhoneDirectSetup ? "保存本机授权" :
                                      workspace.savedOnDevice ? "更新本机授权记录" : "记住此设备",
                                      systemImage: "key.fill")
                            }
                            .disabled(workspace.vaultBusy)
                        }
                        if workspace.savedOnDevice || workspace.logoutRecord?.credentialsCleared == false {
                            Button("删除本机授权记录", role: .destructive) { confirmForget = true }
                                .disabled(workspace.vaultBusy)
                        }
                        if workspace.vaultBusy { ProgressView("正在处理本机授权") }
                        if let message = workspace.vaultMessage {
                            Text(message).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            default: EmptyView()
            }

            if let inbox = workspace.inbox, inbox.hasOpenLiveInbox, workspace.phase == .connected {
                if workspace.voiceAnswerConfigured {
                    Section {
                        if workspace.callMicAllowed {
                            Label("通话麦克风已授权", systemImage: "mic")
                        } else {
                            Button("允许通话使用麦克风") { Task { await workspace.prepareCallMicrophone() } }
                        }
                        if workspace.callCameraAllowed {
                            Label("通话摄像头已授权", systemImage: "video")
                        } else {
                            Button("允许视频通话使用摄像头") { Task { await workspace.prepareCallCamera() } }
                        }
                    } footer: {
                        Text(workspace.isPhoneDirectSetup
                             ? AppLanguage.text("通话前请授权麦克风。发起或接听后，小而美会自动选择本次通话可用的公网中继地址。")
                             : AppLanguage.text("请在通话前完成授权。通话仅在前台可用，接通后默认静音和关闭镜头。权限也可在系统设置中修改。"))
                    }
                }
                Section {
                    NavigationLink {
                        MediaDownloadSettings(workspace: workspace)
                    } label: {
                        Label("媒体下载", systemImage: "internaldrive")
                    }
                }
            }
        }
        .navigationTitle("授权连接")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await workspace.refresh() }
        .task {
            guard let initialSignIn, !initialSignInStarted, scenePhase == .active, !Task.isCancelled else { return }
            initialSignInStarted = true
            switch initialSignIn {
            case .restore: await workspace.resume(userInitiated: true)
            case .savedDevice: await workspace.requestSavedDeviceApproval()
            }
        }
        .task(id: workspace.activePairingPollID) {
            guard let id = workspace.activePairingPollID else { return }
            await workspace.followPairing(id)
        }
        .onAppear { authPanelVisible = true; confirmAndOpenInbox() }
        .onChange(of: workspace.phase) { _, _ in confirmAndOpenInbox() }
        .onChange(of: scenePhase) { _, _ in confirmAndOpenInbox() }
        .onDisappear {
            authPanelVisible = false
            // Do not treat a system-driven disappearance as leaving the
            // authorization page in the app's navigation hierarchy.
            guard scenePhase == .active, UIApplication.shared.applicationState == .active else { return }
            explicitRestore?.cancel()
            explicitRestore = nil
            workspace.cancelPairingIfActive()
            allowsPairingLAN = false
            scannerIP = ""
            qrRenewals = 0
        }
        .alert("记住此设备？", isPresented: $confirmRemember) {
            Button("存入本机钥匙串") { Task { await workspace.rememberLogin() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("需设置锁屏密码。记录只在这台设备解锁时可用，不会同步到其他设备。下次仍需手动恢复。")
        }
        .alert("删除本机授权记录？", isPresented: $confirmForget) {
            Button("删除记录", role: .destructive) { Task { await workspace.forgetLogin() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("下次连接需要扫码。不会清除聊天记录，也不会结束当前已经连接的会话。")
        }
        .alert("退出此账户的微信登录？", isPresented: $confirmLogout) {
            Button("退出微信登录", role: .destructive) {
                guard let selection = logoutSelection else { return }
                let account = workspace.account
                logoutSelection = nil
                Task { await workspace.logout(confirmedAccount: account, selection: selection) }
            }
            Button("取消", role: .cancel) { logoutSelection = nil }
        } message: {
            Text(AppLanguage.text("auth.logout.detail", defaultValue: "账户：\(workspace.account)\n将停止本机会话、清理本机恢复凭据，并提交一次退出请求。保留聊天记录；不会确认其他设备的登录状态。"))
        }
    }

    private var lanCandidate: NativePairingLAN? {
        NativePairingLAN.current(scanner: scannerIP.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func confirmAndOpenInbox() {
        guard authPanelVisible, scenePhase == .active, workspace.phase == .approved,
              !workspace.checking, !confirmingAccount else { return }
        confirmingAccount = true
        pairingFailure = nil
        Task {
            let result = await workspace.finish()
            confirmingAccount = false
            guard scenePhase == .active else { return }
            switch result {
            case .opened:
                if let onInboxOpened { onInboxOpened() }
                else { dismiss() }
            case .inboxUnavailable:
                pairingFailure = .init(message: AppLanguage.text("微信已连接，但本机收件箱暂不可用。请重试同步。"))
            case .interrupted:
                if workspace.phase == .approved { return }
                if case .failed = workspace.phase { return }
                pairingFailure = .init(message: AppLanguage.text("打开账户时连接中断。请查看连接状态或重新扫码。"))
            case .rejected(let message, let hint, let diagnostic):
                pairingFailure = .init(message: message, accountHint: hint, diagnostic: diagnostic)
            }
        }
    }

    @ViewBuilder private var pairingCountdown: some View {
        if let window = workspace.pairingWindow {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let instant = ContinuousClock.now
                let seconds = window.secondsLeft(at: instant)
                let stillChecking = workspace.checking
                if window.stage == .waiting, seconds > 0, let qr = workspace.qr, let image = UIImage(data: qr) {
                    Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                        .frame(maxWidth: 220).padding(12)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .frame(maxWidth: .infinity).accessibilityLabel("授权连接二维码")
                }
                if seconds > 0 {
                    let title: LocalizedStringKey = window.stage == .waiting ? "二维码有效至" : "确认剩余时间"
                    LabeledContent(title, value: AppLanguage.text("auth.qr.seconds", defaultValue: "\(seconds) 秒"))
                        .monospacedDigit()
                } else if stillChecking {
                    ProgressView(workspace.pairingUsesSavedDevice ? AppLanguage.text("正在核对确认状态…") : AppLanguage.text("正在核对最后一次扫码状态…"))
                }
                if window.stage == .waiting && window.generation > 0 {
                    Label("二维码已换新，请扫描当前二维码", systemImage: "arrow.clockwise")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if window.stage == .waiting && window.renewalsRemaining > 0 {
                    Text(AppLanguage.text("auth.qr.renewal.remaining", defaultValue: "未扫码到期后还可换码 \(window.renewalsRemaining) 次"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if window.stage != .approved {
                    if window.transientFailures > 0 {
                        Text(workspace.pairingUsesSavedDevice ? AppLanguage.text("暂时无法检查确认；网络恢复后会继续核对。") : AppLanguage.text("暂时无法检查扫码；网络错误不会触发换码。"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await workspace.checkApproval() }
                    } label: {
                        Label(stillChecking ? AppLanguage.text("正在检查") : AppLanguage.text("立即检查"), systemImage: "arrow.clockwise")
                    }
                    .disabled(scenePhase != .active || window.step(at: instant, checking: stillChecking) != .poll)
                }
            }
        }
    }
}


@MainActor
struct LocalStorageSettings: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scenePhase
    @State private var packUsage: StickerPackCache.Usage?
    @State private var usage: NativeWorkspace.LocalStorageUsage?
    @State private var confirmMedia = false
    @State private var confirmPacks = false
    @State private var confirmKept = false
    @State private var adjustingLimit = false
    @State private var confirmCategory = false
    @State private var cacheCategory: DownloadCacheCategory?
    @State private var refreshToken = UUID()
    @State private var feedback: String?

    private var available: Bool {
        scenePhase == .active && workspace.canManageLocalStorage(in: store)
    }

    var body: some View {
        Form {
            if available {
                Section {
                    footprint("收件箱磁盘占用", usage?.inbox)
                    if let copy = usage?.migrationCopy, copy.fileCount > 0 || copy.partial {
                        footprint("旧版迁移副本", copy)
                    }
                    LabeledContent("本机会话", value: "\(store.chats.count) 个")
                    LabeledContent("已同步消息", value: "\(store.syncedMessageCount) 条")
                    if store.storageSpaceShortage {
                        Label("iPhone 存储空间不足", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("本机聊天")
                } footer: {
                    Text("数据库、旧版迁移副本和媒体缓存分别统计。空间不足时可清理缓存，再手动重试同步；不会自动删除旧消息。")
                }
                Section {
                    footprint("媒体文件缓存", usage?.media)
                    if let usage {
                        Picker("媒体缓存额度", selection: Binding(
                            get: { usage.cacheLimit },
                            set: { bytes in
                                guard available, !adjustingLimit, bytes != usage.cacheLimit else { return }
                                adjustingLimit = true
                                Task {
                                    defer { adjustingLimit = false }
                                    let success = await workspace.changeMediaCacheLimit(bytes, in: store)
                                    guard available else { return }
                                    feedback = success ? "缓存额度已更新。" : "未能更新缓存额度。"
                                    refresh()
                                }
                            }
                        )) {
                            ForEach(AccountMediaCache.cacheLimits, id: \.self) { bytes in
                                Text(bytes >= 1024 * MediaDownloadPolicy.mib
                                     ? "\(bytes / (1024 * MediaDownloadPolicy.mib)) GiB"
                                     : "\(bytes / MediaDownloadPolicy.mib) MiB").tag(bytes)
                            }
                        }
                        .disabled(adjustingLimit || workspace.cleaningLocalStorage)
                    }
                    footprint("聊天表情原件", usage?.stickers)
                    footprint("头像缓存", usage?.avatars)
                    footprint("遗留临时文件", usage?.abandoned)
                    LabeledContent("当前内存媒体", value: size(Int64(workspace.automaticMediaCachedBytes)))
                    LabeledContent("已结束的下载记录", value: "\(workspace.completedLocalDownloadCount) 条")
                    Button("清理下载缓存", role: .destructive) { confirmMedia = true }
                        .disabled(workspace.cleaningLocalStorage || workspace.syncing)
                        .alert("清理本机缓存？", isPresented: $confirmMedia) {
                            Button("清理缓存", role: .destructive) {
                                Task {
                                    let issues = await workspace.clearAllLocalCaches(in: store)
                                    guard available else { return }
                                    feedback = issues.isEmpty ? "已清理下载缓存。" : "未完成：" + issues.joined(separator: "、")
                                    refresh()
                                }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("清理下载的媒体、表情、头像、下载记录和临时文件，并取消已有自动下载待办。聊天、手动保留的原件、已发送媒体副本、登录凭据、草稿和在用文件不受影响。")
                        }
                } header: {
                    Text("媒体与缓存")
                } footer: {
                    Text("不影响微信中的内容、收藏或已导出到「文件」和「照片」的副本。已发送媒体副本仍属于缓存，不是永久备份。")
                    Text("额度只管普通媒体磁盘缓存，不含表情原件缓存、头像、手动保留的原件或聊天记录。磁盘占用按系统分配的文件块统计。")
                }
                Section {
                    if let kept = usage?.kept, kept.fileCount > 0 {
                        footprint("已保留原件", kept)
                        Button("移除本账号保留的原件", role: .destructive) { confirmKept = true }
                            .disabled(workspace.cleaningLocalStorage)
                    } else {
                        Text("尚未保留原件").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("保留在本机")
                } footer: {
                    Text("已校验的原图、原始视频和文件可在预览中选择保留，不计入普通缓存额度，也不会随缓存清理移除。")
                }
                Section {
                    ForEach(DownloadCacheCategory.allCases) { category in
                        Button(role: .destructive) {
                            cacheCategory = category
                            confirmCategory = true
                        } label: {
                            HStack {
                                Text(category.title)
                                Spacer()
                                if let bytes = contentBytes(category) { Text(size(bytes)).foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(workspace.cleaningLocalStorage || workspace.syncing)
                    }
                } header: {
                    Text("按类型清理缓存")
                } footer: {
                    Text("分类显示的是内容大小。其他类型和聊天记录不受影响。来源已过期的附件，清理后可能无法再下载。")
                }
                Section {
                    footprint("本机表情包", usage?.packs)
                    if let packUsage {
                        LabeledContent("已下载", value: AppLanguage.text("stickers.local.count", defaultValue: "\(packUsage.count) 个"))
                        if packUsage.protectedCount > 0 {
                            LabeledContent("待确认，保留", value: AppLanguage.text("stickers.local.count", defaultValue: "\(packUsage.protectedCount) 个"))
                        }
                    }
                    Button("清理已下载的表情包", role: .destructive) { confirmPacks = true }
                        .disabled(packUsage.map { $0.count <= $0.protectedCount } ?? true)
                        .alert("清理本机表情包副本？", isPresented: $confirmPacks) {
                            Button("清理本机副本", role: .destructive, action: clearPacks)
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("只清理本机下载的副本，保留待确认的下载，不会移除微信中的表情包或收藏。")
                        }
                } header: {
                    Text("表情包")
                }
                if let feedback {
                    Section { Text(feedback).foregroundStyle(.secondary) }
                }
            } else {
                ContentUnavailableView("当前账号不可用", systemImage: "lock")
            }
        }
        .navigationTitle("本机存储")
        .navigationBarTitleDisplayMode(.inline)
        .alert("移除本账号保留的原件？", isPresented: $confirmKept) {
            Button("移除", role: .destructive) {
                Task {
                    let complete = await workspace.clearKeptMedia(in: store)
                    guard available else { return }
                    feedback = complete ? "已移除本账号保留的原件。" : "未能移除保留的原件。"
                    refresh()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("不会删除聊天记录或已导出的文件。来源已过期的原件可能无法重新下载。")
        }
        .alert("清理这类缓存？", isPresented: $confirmCategory, presenting: cacheCategory) { category in
            Button("清理", role: .destructive) {
                Task {
                    let complete = await workspace.clearLocalCache(category, in: store)
                    guard available else { return }
                    feedback = complete ? "已清理：" + category.title : "未能清理：" + category.title
                    refresh()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { category in
            Text("只清理「\(category.title)」的本机副本及对应旧下载待办。")
        }
        .toolbar {
            if available {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新", systemImage: "arrow.clockwise", action: refresh)
                        .labelStyle(.iconOnly)
                }
            }
        }
        .onChange(of: available, initial: true) { _, isAvailable in
            if isAvailable { refresh() }
            else {
                packUsage = nil
                usage = nil
                confirmMedia = false
                confirmPacks = false
                confirmKept = false
                confirmCategory = false
                cacheCategory = nil
                feedback = nil
            }
        }
        .task(id: available ? refreshToken : nil) {
            guard available else { return }
            let result = await workspace.localStorageUsage(in: store)
            if available && !Task.isCancelled { usage = result }
        }
    }

    private func contentBytes(_ category: DownloadCacheCategory) -> Int64? {
        guard let usage else { return nil }
        switch category {
        case .avatars: return usage.avatars?.logicalBytes
        case .temporary: return usage.abandoned?.logicalBytes
        case .stickers:
            return Int64(clamping: usage.mediaByCategory[category, default: 0]) + (usage.stickers?.logicalBytes ?? 0)
        default: return Int64(clamping: usage.mediaByCategory[category, default: 0])
        }
    }

    private func footprint(_ title: LocalizedStringKey, _ usage: LocalStorageFootprint?) -> some View {
        LabeledContent(title) {
            if let usage {
                VStack(alignment: .trailing, spacing: 3) {
                    Text("磁盘占用：\(size(usage.allocatedBytes))")
                    Text("文件大小：\(size(usage.logicalBytes))")
                    Text("文件数：\(usage.fileCount)")
                    if usage.partial { Text("统计未完成").foregroundStyle(.orange) }
                }
                .font(.footnote)
                .multilineTextAlignment(.trailing)
            } else {
                Text("暂不可读取")
            }
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func refresh() {
        packUsage = workspace.localStickerPackUsage(in: store)
        refreshToken = UUID()
    }

    private func clearPacks() {
        switch workspace.clearDownloadedStickerPacks(in: store) {
        case .cleared(let count): feedback = AppLanguage.text("stickers.local.cleared", defaultValue: "已清理 \(count) 个本机副本。")
        case .busy: feedback = AppLanguage.text("表情库正在处理另一项操作，请稍后再试。")
        case .incomplete: feedback = AppLanguage.text("未能完成清理，请查看剩余数量后重试。")
        case .unavailable: feedback = AppLanguage.text("当前账号不可用，未清理。")
        }
        refresh()
    }
}

@MainActor
struct MediaDownloadSettings: View {
    let workspace: NativeWorkspace
    @State private var failed = false

    var body: some View {
        Form {
            if workspace.phase == .connected {
                Section {
                    Toggle("Wi-Fi 下自动下载", isOn: Binding(
                        get: { workspace.mediaPolicy.allowsWifi },
                        set: { enabled in
                            var next = workspace.mediaPolicy
                            next.allowsWifi = enabled
                            failed = !workspace.changeMediaPolicy(next)
                        }
                    ))
                    Toggle("移动流量下自动下载", isOn: Binding(
                        get: { workspace.mediaPolicy.allowsCellular },
                        set: { enabled in
                            var next = workspace.mediaPolicy
                            next.allowsCellular = enabled
                            failed = !workspace.changeMediaPolicy(next)
                        }
                    ))
                    LabeledContent("当前策略", value: workspace.mediaPolicy.mode.title)
                    Toggle("自动加载聊天预览", isOn: Binding(
                        get: { workspace.mediaPolicy.visiblePreviewsEnabled },
                        set: { enabled in
                            var next = workspace.mediaPolicy
                            next.loadVisiblePreviews = enabled
                            failed = !workspace.changeMediaPolicy(next)
                        }
                    ))
                    if workspace.mediaPolicy.visiblePolicy.mode != .off {
                        ForEach(MediaDownloadPolicy.Category.allCases, id: \.self) { category in
                            Picker(category.title, selection: Binding(
                                get: { workspace.mediaPolicy.limit(for: category) },
                                set: { set(limit: $0, category: category) }
                            )) {
                                ForEach(MediaDownloadPolicy.categoryLimits, id: \.self) { bytes in
                                    Text(bytes == 0 ? AppLanguage.text("仅手动") :
                                         bytes < MediaDownloadPolicy.mib ? "512 KiB" : "\(bytes / MediaDownloadPolicy.mib) MiB")
                                        .tag(bytes)
                                }
                            }
                        }
                    }
                    if failed { Text("设置未能保存，仍使用原设置。").font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text("可分别配置是否允许在 Wi-Fi 或移动流量下自动下载；全部关闭则仅手动下载，全部开启则 Wi-Fi 与流量均自动下载。低数据模式下仍需手动下载。")
                }
                if workspace.mediaPolicy.visiblePolicy.mode != .off {
                    Section("本次连接") {
                        if workspace.mediaQueueBlockedAccount == workspace.account, let issue = workspace.automaticMediaQueueIssue {
                            Label(issue, systemImage: "exclamationmark.circle")
                            Button("重试下载队列") { workspace.retryAutomaticMediaQueue() }
                        } else if workspace.pausesAutomaticMediaForCall {
                            Label("通话期间暂停自动下载", systemImage: "pause.circle")
                        } else if let active = workspace.automaticMediaActivity.active {
                            AutomaticMediaStatusRow(status: active)
                        } else if !workspace.mediaPolicy.visiblePolicy.allows(workspace.mediaNetwork, foreground: true) {
                            Label("等待符合设置的网络", systemImage: "wifi.slash")
                                .foregroundStyle(.secondary)
                        }
                        LabeledContent("待下载", value: String(workspace.automaticMediaWaiting))
                        LabeledContent("已校验的临时媒体",
                            value: ByteCountFormatter.string(fromByteCount: Int64(workspace.automaticMediaCachedBytes), countStyle: .file))
                        if workspace.automaticMediaActivity.active != nil || workspace.automaticMediaWaiting > 0 {
                            Button("停止本轮自动下载", role: .cancel) { workspace.cancelAutomaticMedia() }
                        }
                    }
                    if !workspace.automaticMediaActivity.issues.isEmpty {
                        Section {
                            ForEach(workspace.automaticMediaActivity.issues) { issue in
                                VStack(alignment: .leading, spacing: 4) {
                                    if let title = workspace.inbox?.snapshot.directory?.contacts[issue.id.key.threadID]?.displayName {
                                        Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                                    }
                                    AutomaticMediaStatusRow(status: issue)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        } header: {
                            Text("近期未自动下载")
                        } footer: {
                            Text("可以回到原消息，尝试手动获取。")
                        }
                    }
                    Section {
                        Text("每次连接最多自动下载 64 MiB，内存暂存上限为 32 MiB。本机磁盘缓存可重复使用，但不是长期备份。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock")
            }
        }
        .navigationTitle("媒体下载")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func set(mode: MediaDownloadPolicy.Mode? = nil, limit: UInt64? = nil, category: MediaDownloadPolicy.Category? = nil) {
        var next = workspace.mediaPolicy
        if let mode { next.mode = mode }
        if let limit, let category { next.setLimit(limit, for: category) }
        failed = !workspace.changeMediaPolicy(next)
    }
}

struct AutomaticMediaStatusRow: View {
    let status: AutomaticMediaActivity.Row

    var body: some View {
        let title = status.id.kind.title
        Group {
            switch status.phase {
            case .fetching:
                ProgressView(AppLanguage.text("media.auto.staging", defaultValue: "正在下载并校验\(title)"))
            case .receiving(let bytes, let total):
                ProgressView(value: Double(bytes), total: Double(total)) {
                    Text(AppLanguage.text("media.auto.downloading", defaultValue: "正在下载\(title)"))
                } currentValueLabel: {
                    Text("\(size(bytes)) / \(size(total))").monospacedDigit()
                }
            case .verifying:
                ProgressView(AppLanguage.text("media.auto.verifying", defaultValue: "已收齐，正在校验\(title)"))
            case .unavailable:
                Label(AppLanguage.text("media.auto.failed", defaultValue: "\(title)未能自动下载"), systemImage: "exclamationmark.circle")
                    .accessibilityHint("可以打开原消息尝试手动获取")
            case .connectionLimit:
                Label(AppLanguage.text("media.auto.limit", defaultValue: "\(title)未下载：已达本次连接上限"), systemImage: "pause.circle")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .tint(.teal)
    }

    private func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
