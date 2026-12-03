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

private final class UITestInboxPersistence: InboxPersistence {
    private var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@main
@MainActor
struct XiaoeMeiApp: App {
    @UIApplicationDelegateAdaptor(MessageNotificationDelegate.self) private var notificationDelegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system.rawValue
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system.rawValue
    @State private var store = makeInbox()
    @State private var connection = AccountConnection(driver: FixtureSessionDriver())
    @State private var native = offlineUITest ? nil : NativeWorkspace.provisioned()
    @State private var directAccounts = offlineUITest ? [] : NativeWorkspace.configuredPhoneAccounts()
    @State private var setupDirect = false
    @State private var setupOwner: NativeWorkspace?
    @State private var directNotice: DirectNotice?
    @State private var unreadBadge = HomeUnreadBadgeUpdater { count in
        let center = UNUserNotificationCenter.current()
        guard (try? await MessageNotificationAccess.read(center: center))?.badge == true else { return }
        try? await center.setBadgeCount(count)
    }

    #if OFFLINE_UI_TEST_HOST
    private static let offlineUITest = true
    #else
    private static let offlineUITest = false
    #endif

    init() { PrivateThread.clearTemporary() }

    private static func makeInbox() -> DemoStore {
        #if OFFLINE_UI_TEST_HOST
        return DemoStore(source: FixturePacketSource(), disk: UITestInboxPersistence())
        #else
        return DemoStore(liveAccount: "not_configured", disk: UITestInboxPersistence())
        #endif
    }

    private var badgeValue: Int? {
        guard !Self.offlineUITest, scenePhase == .active else { return nil }
        guard UIApplication.shared.isProtectedDataAvailable, let native, let inbox = native.inbox,
              native.connectedInboxLease(store: inbox) != nil else { return 0 }
        return inbox.homeUnreadBadgeCount
    }

    private struct DirectNotice: Identifiable {
        let id = UUID()
        let title: String
        let text: String
    }

    var body: some Scene {
        WindowGroup {
            #if OFFLINE_UI_TEST_HOST
            if ProcessInfo.processInfo.arguments.contains(OfflineTimelineFixture.launchFlag) { OfflineTimelineFixture() }
            else { mainContent }
            #else
            mainContent
            #endif
        }
    }

    private var mainContent: some View {
        RootView(store: store, connection: connection, native: native, directAccounts: directAccounts,
                 configureDirect: configureDirect, selectDirect: selectDirect,
                 refreshDirect: refreshDirect, removeDirect: removeDirect,
                 renameDirect: renameDirect,
                 appearance: Binding(get: { AppAppearance(saved: appearance) }, set: { appearance = $0.rawValue }),
                 language: Binding(get: { AppLanguage(saved: language) }, set: { language = $0.rawValue }))
            .id(native.map(ObjectIdentifier.init))
            .tint(AppPalette.accent)
            .sheet(isPresented: $setupDirect, onDismiss: {
                setupOwner = nil
                native?.setForeground(scenePhase == .active)
            }) {
                let expected = setupOwner
                DirectPhoneSetupPanel(previous: expected, permitted: {
                    setupDirect && native === expected && scenePhase == .active
                }) { next in
                    setupDirect = false
                    useWorkspace(next)
                }
            }
            .alert(item: $directNotice) { notice in
                Alert(title: Text(notice.title), message: Text(notice.text), dismissButton: .default(Text("好")))
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard !Self.offlineUITest else { return }
                if phase == .active {
                    if native == nil, !setupDirect { native = NativeWorkspace.provisioned() }
                    directAccounts = NativeWorkspace.configuredPhoneAccounts()
                }
                native?.setForeground(phase == .active && !setupDirect, suspendingScene: phase != .active)
                if phase == .background {
                    connection.enteredBackground()
                    store.clearAttachmentDrafts()
                    native?.enteredBackground()
                } else if phase == .active { connection.enteredForeground() }
            }
            .onChange(of: badgeValue, initial: true) { _, value in unreadBadge.update(value) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                native?.protectedDataWillLock()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                guard !Self.offlineUITest else { return }
                native?.protectedDataDidUnlock()
                guard scenePhase == .active, !setupDirect else { return }
                if native == nil {
                    native = NativeWorkspace.provisioned()
                    directAccounts = NativeWorkspace.configuredPhoneAccounts()
                    native?.setForeground(true)
                }
            }
            .preferredColorScheme(AppAppearance(saved: appearance).preferredScheme)
            .environment(\.locale, AppLanguage(saved: language).locale)
    }

    private func configureDirect() {
        guard !Self.offlineUITest, !setupDirect, scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              native?.canRemovePhoneSetup ?? true,
              directAccounts.count < DirectPhoneRoutes.maxAccounts else { return }
        setupOwner = native
        native?.setForeground(false)
        setupDirect = true
    }

    private func selectDirect(_ account: String, from expected: NativeWorkspace) {
        guard scenePhase == .active, native === expected, !setupDirect else { return }
        do {
            useWorkspace(try expected.selectPhoneSetup(account))
        } catch {
            directAccounts = NativeWorkspace.configuredPhoneAccounts()
            directNotice = .init(title: AppLanguage.text("未能切换账号"), text: AppLanguage.text("请确认设备已解锁，且当前账号已断开。"))
        }
    }

    private func renameDirect(_ entry: DirectPhoneAccountEntry, alias: String, from expected: NativeWorkspace) throws {
        guard scenePhase == .active, native === expected, !setupDirect else { throw DirectPhoneProfile.Issue.storageChanged }
        directAccounts = try expected.renamePhoneAccount(entry, to: alias)
    }

    private func useWorkspace(_ next: NativeWorkspace?) {
        if let previous = native {
            previous.setForeground(false)
            previous.close()
        }
        if next != nil { connection.disconnect() }
        native = next
        directAccounts = NativeWorkspace.configuredPhoneAccounts()
        next?.setForeground(scenePhase == .active)
    }

    private func removeDirect() {
        guard let workspace = native, workspace.canRemovePhoneSetup else { return }
        Task {
            let removed = await workspace.removePhoneSetup()
            guard native === workspace else { return }
            if removed {
                useWorkspace(NativeWorkspace.provisioned())
            } else if scenePhase == .active {
                directNotice = .init(title: AppLanguage.text("无法移除直连配置"), text: AppLanguage.text("请确认设备已解锁且微信连接已断开。聊天记录未删除。"))
            }
        }
    }

    private func refreshDirect() {
        guard let workspace = native, workspace.canRemovePhoneSetup, scenePhase == .active else { return }
        Task {
            do {
                let replacement = try await workspace.refreshPhoneSetup()
                guard native === workspace else { return }
                if let replacement {
                    useWorkspace(replacement)
                    if scenePhase == .active {
                        directNotice = .init(title: AppLanguage.text("微信地址已更新"), text: AppLanguage.text("保留了本机授权。已有有效授权时会自动恢复连接。"))
                    }
                } else if scenePhase == .active {
                    directNotice = .init(title: AppLanguage.text("地址没有变化"), text: AppLanguage.text("原配置和本机授权保持不变。"))
                }
            } catch {
                if native === workspace, scenePhase == .active {
                    directNotice = .init(title: AppLanguage.text("未能更新微信地址"), text: AppLanguage.text("原配置和授权保持不变。请检查网络后再试；不会自动重连。"))
                }
            }
        }
    }


}

@MainActor
private struct RootView: View {
    private enum WorkspaceTab: Hashable { case messages, contacts, moments, favorites, settings }
    @State private var selectedWorkspaceTab: WorkspaceTab = .messages
    let store: DemoStore
    let connection: AccountConnection
    let native: NativeWorkspace?
    let directAccounts: [DirectPhoneAccountEntry]
    let configureDirect: () -> Void
    let selectDirect: (String, NativeWorkspace) -> Void
    let refreshDirect: () -> Void
    let removeDirect: () -> Void
    let renameDirect: (DirectPhoneAccountEntry, String, NativeWorkspace) throws -> Void
    @Binding var appearance: AppAppearance
    @Binding var language: AppLanguage
    @Environment(\.scenePhase) private var scenePhase
    @State private var requestingBadgePermission = false
    @State private var badgePermissionDenied = false
    @State private var confirmRemoveDirect = false
    @State private var confirmRefreshDirect = false
    @State private var callConfirmation: CallConfirmation?
    @State private var confirmCallAction = false
    @State private var conferenceChatRoute: ConferenceChatRoute?
    @State private var conferenceConfirmation: ForegroundCallNotices.Conference?
    @State private var confirmConference = false
    @State private var groupVoiceInviteRoute: GroupVoiceInviteRoute?
    @State private var rosterRoute: CallRosterRoute?
    @State private var videoPresentation = VideoCallPresentation()
    @State private var messageNoticeRoute: MessageNoticeRoute?
    @State private var quickReplyRoute: QuickReplyRoute?
    @State private var failedNoticeSetting = false

    private struct MessageNoticeRoute: Identifiable {
        let id: UUID
        let message: MessageKey
        let inbox: ObjectIdentifier
    }
    private struct QuickReplyRoute: Identifiable {
        let review: ForegroundReplyReview
        let inbox: ObjectIdentifier
        let lease: UUID
        var id: UUID { review.id }
    }


    private struct CallConfirmation {
        let notice: ForegroundCallNotices.Notice
        let answer: Bool
    }

    private struct ConferenceChatRoute: Identifiable {
        let id: String
        let inbox: ObjectIdentifier
    }

    private struct GroupVoiceInviteRoute: Identifiable {
        let id: String
        let room: String
        let inbox: ObjectIdentifier
    }

    private struct CallRosterRoute: Identifiable {
        let id: String
    }

    private var presentedVideoID: String? {
        guard let native, let call = native.voiceDisplay, call.video, call.phase == .ready,
              scenePhase == .active || native.pictureInPictureCallID == call.id ||
                native.backgroundPictureInPictureCallID == call.id else { return nil }
        return call.id
    }

    private var videoLayout: VideoCallPresentation.Mode {
        videoPresentation.layout(for: presentedVideoID)
    }

    private var rosterCallID: String? {
        guard scenePhase == .active, let call = native?.voiceDisplay,
              call.phase == .ready || call.phase == .ringing else { return nil }
        return call.id
    }

    var body: some View {
        workspaceTabs
            .allowsHitTesting(videoLayout != .fullscreen)
            .accessibilityHidden(videoLayout == .fullscreen)
            .overlay(alignment: .bottomTrailing) { videoPresentationOverlay }
            .onChange(of: presentedVideoID, initial: true) { _, current in
                videoPresentation.observe(current)
            }
            .sheet(item: $groupVoiceInviteRoute) { route in
                if let native, let inbox = native.inbox, ObjectIdentifier(inbox) == route.inbox,
                   let chat = inbox.knownGroupChat(route.room) {
                    GroupVoicePicker(workspace: native, store: inbox, chat: chat, callID: route.id)
                }
            }
            .sheet(item: $rosterRoute) { route in
                if let native, rosterCallID == route.id {
                    CallRosterPanel(native: native, id: route.id)
                        .presentationDetents([.medium, .large])
                }
            }
            .onChange(of: rosterCallID) { _, id in
                if rosterRoute?.id != id { rosterRoute = nil }
            }
            .sheet(item: $messageNoticeRoute) { route in
                if let native, let inbox = liveInbox, ObjectIdentifier(inbox) == route.inbox,
                   let (chat, key) = inbox.taskDestinations([(route.message, nil)])[route.message] {
                    NavigationStack {
                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { messageNoticeRoute = nil }
                                }
                            }
                    }
                } else {
                    ContentUnavailableView(AppLanguage.text("原消息已不可查看"), systemImage: "bubble.left")
                }
            }
            .sheet(item: $quickReplyRoute) { route in
                if let native, let inbox = liveInbox, ObjectIdentifier(inbox) == route.inbox,
                   native.connectedInboxLease(store: inbox) == route.lease {
                    ForegroundQuickReplyPanel(review: route.review, scope: route.lease, store: inbox, workspace: native) {
                        quickReplyRoute = nil
                    }
                } else {
                    ContentUnavailableView(AppLanguage.text("回复已不可提交"), systemImage: "lock")
                }
            }
            .task(id: savedAuthorizationRefresh) {
                guard savedAuthorizationRefresh != nil else { return }
                await native?.readRememberedLogin()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    messageNoticeRoute = nil
                    quickReplyRoute = nil
                }
            }
    }

    private var savedAuthorizationRefresh: NativeConnectionPhase? {
        guard scenePhase == .active, let native, !native.isPhoneDirectSetup else { return nil }
        switch native.phase {
        case .idle, .failed, .connected: return native.phase
        default: return nil
        }
    }

    private var accountEntry: PhoneWorkspaceEntry {
        .init(provisioned: native != nil, connected: native?.phase == .connected,
              inboxOpen: native?.inbox?.hasOpenLiveInbox == true)
    }

    private var liveInbox: DemoStore? {
        accountEntry == .liveInbox ? native?.inbox : nil
    }

    @ViewBuilder private func accountTab<Content: View>(title: LocalizedStringKey, symbol: String,
        showingMessages: Bool = false, @ViewBuilder content: (DemoStore, NativeWorkspace?) -> Content
    ) -> some View {
        if let native {
            if let inbox = showingMessages ? native.messageInboxForDisplay : liveInbox {
                NavigationStack { content(inbox, native) }
                    .id(ObjectIdentifier(inbox))
            } else if showingMessages && native.messagesReconnecting {
                NavigationStack {
                    List { EmptyView() }
                        .navigationTitle(AppLanguage.text("正在重连"))
                }
            } else {
                NavigationStack {
                    PhoneConnectionGate(title: title, symbol: symbol, entry: accountEntry, workspace: native) {
                        openVerifiedInbox(for: native)
                    }
                }
            }
        } else {
            #if OFFLINE_UI_TEST_HOST
            NavigationStack { content(store, nil) }
                .id(ObjectIdentifier(store))
                .safeAreaInset(edge: .top, spacing: 0) {
                    Button(action: configureDirect) {
                        HStack {
                            Label("配置 iPhone 直连", systemImage: "iphone.radiowaves.left.and.right")
                                .font(.subheadline.weight(.semibold))
                            Spacer(minLength: 12)
                            Text("当前为演示").font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(.regularMaterial)
                }
            #else
            NavigationStack {
                ContentUnavailableView {
                    Label("尚未添加微信账号", systemImage: symbol)
                } actions: {
                    Button("添加微信账号", action: configureDirect).buttonStyle(.borderedProminent)
                }
                .navigationTitle(title)
            }
            #endif
        }
    }

    private func setVideoLayout(_ mode: VideoCallPresentation.Mode, for id: String) {
        videoPresentation.select(mode, for: id, currentID: presentedVideoID)
    }

    private func updateHomeBadge(_ enabled: Bool, in inbox: DemoStore) {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              let native, liveInbox === inbox, let lease = native.connectedInboxLease(store: inbox) else { return }
        badgePermissionDenied = false
        guard enabled else {
            failedNoticeSetting = !inbox.setHomeUnreadBadge(false)
            return
        }
        requestingBadgePermission = true
        Task {
            defer { requestingBadgePermission = false }
            let access = try? await MessageNotificationAccess.read(requestIfEligible: true)
            guard !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable,
                  liveInbox === inbox, native.connectedInboxLease(store: inbox) == lease else { return }
            guard access?.badge == true else { badgePermissionDenied = true; return }
            failedNoticeSetting = !inbox.setHomeUnreadBadge(true)
        }
    }

    private func requestMessageNotificationPermissions() {
        Task { _ = try? await MessageNotificationAccess.read(requestIfEligible: true) }
    }

    private func inviteToActiveGroup(_ call: VoiceCallDisplay, native: NativeWorkspace) {
        guard native.voiceDisplay?.id == call.id, let chat = native.groupVoiceInviteChat, let inbox = native.inbox else { return }
        groupVoiceInviteRoute = .init(id: call.id, room: chat.id, inbox: ObjectIdentifier(inbox))
    }

    private func openCallRoster(_ id: String) {
        guard rosterCallID == id else { return }
        rosterRoute = .init(id: id)
    }

    @ViewBuilder
    private var videoPresentationOverlay: some View {
        if let native, let call = native.voiceDisplay, call.id == presentedVideoID {
            switch videoLayout {
            case .docked:
                EmptyView()
            case .floating:
                FloatingVideoCall(
                    native: native, call: call,
                    anchor: videoPresentation.anchor(for: call.id),
                    move: { videoPresentation.move($0, for: call.id, currentID: presentedVideoID) },
                    expand: { setVideoLayout(.fullscreen, for: call.id) },
                    dock: { setVideoLayout(.docked, for: call.id) }
                )
                .id(call.id)
            case .fullscreen:
                FullscreenVideoCall(
                    native: native, call: call,
                    minimize: { setVideoLayout(.floating, for: call.id) },
                    dock: { setVideoLayout(.docked, for: call.id) },
                    roster: { openCallRoster(call.id) },
                    invite: native.groupVoiceInviteChat != nil ? { inviteToActiveGroup(call, native: native) } : nil
                )
            }
        }
    }

    private func openVerifiedInbox(for workspace: NativeWorkspace) {
        guard native === workspace, scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              accountEntry.canOpenAfterPairing else { return }
        selectedWorkspaceTab = .messages
    }

    private var workspaceTabs: some View {
        TabView(selection: $selectedWorkspaceTab) {
            accountTab(title: "消息", symbol: "bubble.left.and.bubble.right", showingMessages: true) { inbox, workspace in
                ConversationInbox(store: inbox, workspace: workspace)
            }
            .tabItem { Label("消息", systemImage: "bubble.left.and.bubble.right") }
            .badge(accountEntry == .offlineDemo ? store.unreadCount : native?.messageInboxForDisplay?.unreadCount ?? 0)
            .tag(WorkspaceTab.messages)

            accountTab(title: "通讯录", symbol: "person.2") { inbox, workspace in
                ContactsDirectory(store: inbox, workspace: workspace)
            }
            .tabItem { Label("通讯录", systemImage: "person.2") }
            .tag(WorkspaceTab.contacts)

            accountTab(title: "朋友圈", symbol: "photo.on.rectangle.angled") { _, workspace in
                if let workspace { MomentsPanel(workspace: workspace) }
                else { ContentUnavailableView("朋友圈需要授权连接", systemImage: "photo.on.rectangle.angled") }
            }
            .tabItem { Label("朋友圈", systemImage: "photo.on.rectangle.angled") }
            .badge(native?.momentsFeed.interactionsState.unreadIds.count ?? 0)
            .tag(WorkspaceTab.moments)

            accountTab(title: "收藏", symbol: "bookmark", showingMessages: true) { inbox, workspace in
                if let workspace { CloudFavoritesPanel(workspace: workspace, inbox: inbox) }
                else { ContentUnavailableView("收藏需要授权账号", systemImage: "bookmark") }
            }
            .tabItem { Label("收藏", systemImage: "bookmark") }
            .tag(WorkspaceTab.favorites)

            NavigationStack {
                Form {
                    Section("偏好设置") {
                        Picker(selection: $language) {
                            ForEach(AppLanguage.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        } label: {
                            Label("语言", systemImage: "globe")
                        }
                        NavigationLink {
                            AppAppearancePanel(selection: $appearance)
                        } label: {
                            LabeledContent { Text(appearance.title) } label: {
                                Label("外观", systemImage: "circle.lefthalf.filled")
                            }
                        }
                    }
                    Section("连接") {
                        LabeledContent("运行方式", value: accountEntry.title)
                        if let native {
                            NavigationLink {
                                AuthorizedSessionPanel(workspace: native) { openVerifiedInbox(for: native) }
                            } label: {
                                LabeledContent("授权连接", value: native.phase == .connected && native.connectionTitle == native.phase.title
                                    ? native.accountDisplayName : native.connectionTitle)
                            }
                            if native.isPhoneDirectSetup {
                                NavigationLink {
                                    DirectPhoneAccountsPanel(workspace: native, accounts: directAccounts,
                                                             add: configureDirect, select: { selectDirect($0, native) },
                                                             rename: { try renameDirect($0, $1, native) })
                                } label: {
                                    LabeledContent("直连账号", value: AppLanguage.text("auth.accounts.count", defaultValue: "\(directAccounts.count) 个"))
                                }
                                DisclosureGroup("高级诊断") {
                                    Button { confirmRefreshDirect = true } label: {
                                        Label("更新微信地址", systemImage: "arrow.clockwise")
                                    }
                                    .disabled(!native.canRemovePhoneSetup)
                                    .confirmationDialog("更新直连地址？", isPresented: $confirmRefreshDirect, titleVisibility: .visible) {
                                        Button("重新解析地址", action: refreshDirect)
                                        Button("取消", role: .cancel) {}
                                    } message: {
                                        Text("只更新此设备的内置微信地址。不会清除本机授权或自动重连。")
                                    }
                                }
                                Button("移除 iPhone 直连配置", role: .destructive) { confirmRemoveDirect = true }
                                    .disabled(!native.canRemovePhoneSetup)
                                    .alert("移除当前账号的直连配置？", isPresented: $confirmRemoveDirect) {
                                        Button("移除配置和本机授权", role: .destructive, action: removeDirect)
                                        Button("取消", role: .cancel) {}
                                    } message: {
                                        Text("只移除当前账号在这台 iPhone 上的配置与授权，不向微信提交退出，不删除聊天，也不影响其他账号。重新添加该账号后需要扫码。")
                                    }
                            }
                        } else {
                            LabeledContent("真实微信", value: "未配置")
                            Button(action: configureDirect) {
                                Label("配置 iPhone 直连", systemImage: "iphone.radiowaves.left.and.right")
                            }
                        }
                    }
                    if let native {
                        Section("存储") {
                            if let inbox = liveInbox {
                                NavigationLink {
                                    LocalStorageSettings(store: inbox, workspace: native)
                                        .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("本机存储", systemImage: "internaldrive")
                                }
                                NavigationLink {
                                    LocalTaskCenter(store: inbox, workspace: native, downloadsOnly: true) { chat, key in
                                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                    }
                                    .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("下载中心", systemImage: "arrow.down.circle")
                                }
                            } else {
                                LabeledContent("本机存储", value: "连接后可用")
                            }
                        }
                    }
                    Section {
                        if let native, let inbox = liveInbox {
                            NavigationLink {
                                List {
                                    NavigationLink {
                                        LocalTaskCenter(store: inbox, workspace: native) { chat, key in
                                            Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                        }
                                    } label: {
                                        Label("本机任务", systemImage: "list.bullet.rectangle")
                                    }
                                    NavigationLink {
                                        LocalSyncActivity(store: inbox, workspace: native) { chat, key in
                                            Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                        }
                                    } label: {
                                        Label("同步记录", systemImage: "clock.arrow.circlepath")
                                    }
                                }
                                .navigationTitle("故障与记录")
                            } label: {
                                Label("故障与记录", systemImage: "cross.case")
                            }
                        }
                    }
                    Section {
                        NavigationLink {
                            MessageNotificationSettingsPanel()
                        } label: {
                            Label("系统通知与测试", systemImage: "bell.badge")
                        }
                        if let native {
                            DisclosureGroup("高级通知诊断") {
                                Button("复制最近提醒诊断", systemImage: "doc.on.doc") {
                                    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
                                    ChatClipboard.copy("XiaoeMei foreground notice v1\nbuild=\(build)\nresult=\(native.foregroundMessageDiagnostic ?? "NO-DECISION")")
                                    UIAccessibility.post(notification: .announcement,
                                                         argument: AppLanguage.text("已复制提醒诊断"))
                                }
                            }
                        }
                        if let inbox = liveInbox {
                            Toggle("新消息提醒", isOn: Binding(get: {
                                inbox.foregroundChatAlertsEnabled
                            }, set: { enabled in
                                guard scenePhase == .active, liveInbox === inbox else { return }
                                failedNoticeSetting = !inbox.setForegroundChatAlerts(enabled)
                                if enabled && !failedNoticeSetting { requestMessageNotificationPermissions() }
                                if !enabled && !inbox.foregroundChatAlertsEnabled { native?.dismissForegroundChatNotice() }
                            }))
                            Toggle("消息提示音", systemImage: "speaker.wave.2", isOn: Binding(get: {
                                inbox.foregroundChatSoundEnabled
                            }, set: { enabled in
                                guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                                      liveInbox === inbox else { return }
                                failedNoticeSetting = !inbox.setForegroundChatSound(enabled)
                                if enabled && !failedNoticeSetting { requestMessageNotificationPermissions() }
                            }))
                            .disabled(!inbox.foregroundChatAlertsEnabled)
                            Toggle("主屏幕未读角标", systemImage: "app.badge", isOn: Binding(get: {
                                inbox.homeUnreadBadgeEnabled
                            }, set: { enabled in
                                updateHomeBadge(enabled, in: inbox)
                            }))
                            .disabled(requestingBadgePermission)
                            if badgePermissionDenied {
                                Text("系统未允许角标。可在 iPhone 的小而美设置中开启。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Toggle("前台来电铃声", systemImage: "phone.arrow.down.left", isOn: Binding(get: {
                                inbox.foregroundCallSoundEnabled
                            }, set: { enabled in
                                guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                                      liveInbox === inbox else { return }
                                failedNoticeSetting = !inbox.setForegroundCallSound(enabled)
                            }))
                        }
                        if let native, native.isPhoneDirectSetup {
                            Toggle("后台无声保活推送", systemImage: "antenna.radiowaves.left.and.right", isOn: Binding(get: {
                                native.backgroundKeepAliveEnabled
                            }, set: { enabled in
                                native.backgroundKeepAliveEnabled = enabled
                                if enabled { requestMessageNotificationPermissions() }
                            }))
                            if native.backgroundKeepAliveEnabled {
                                Toggle("低电量模式自动暂停", systemImage: "battery.25percent", isOn: Binding(get: {
                                    native.backgroundKeepAlivePauseInLowPower
                                }, set: { enabled in
                                    native.backgroundKeepAlivePauseInLowPower = enabled
                                }))
                            }
                        }
                    } header: {
                        Text("消息通知")
                    } footer: {
                        Text("提示音和来电铃声遵循 iPhone 的静音设置，横幅和角标独立显示。开启后台无声保活推送后，退到后台将以低功耗 8 kHz 静音混音维持长连接，不打断音乐/通话、不占用控制中心，并在低电量模式自动暂停；锁屏期间仅发提示通知，解锁后同步完整内容。")
                    }
                }
                .navigationTitle("设置")
                .alert("未能保存提醒设置", isPresented: $failedNoticeSetting) {
                    Button("好", role: .cancel) {}
                }
            }
            .tabItem { Label("设置", systemImage: "gearshape") }
            .tag(WorkspaceTab.settings)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let native {
                VStack(spacing: 4) {
                    if let display = native.voiceDisplay {
                        if display.id == presentedVideoID, videoLayout == .docked, display.conference {
                            ConferenceVideoStage(receiver: native.callVideoReceiver, playing: native.callHasPicture,
                                rotated: native.callVideoRotated, choices: native.conferenceVideoChoices,
                                selected: native.conferenceVideoFocus, unavailable: native.conferenceVideoUnavailable,
                                select: native.focusConferenceVideo, camera: native.callCameraStatus,
                                preview: native.callCameraPreview, toggleCamera: native.toggleCallCamera)
                            .overlay(alignment: .topLeading) { inlineVideoControls(display.id) }
                        } else if display.id == presentedVideoID, videoLayout == .docked {
                            LiveVideoStage(receiver: native.callVideoReceiver,
                                           playing: native.callHasPicture, rotated: native.callVideoRotated,
                                           camera: native.callCameraStatus, preview: native.callCameraPreview,
                                           toggleCamera: native.toggleCallCamera)
                            .overlay(alignment: .topLeading) { inlineVideoControls(display.id) }
                        }
                        LiveVoiceBar(call: display, mute: native.toggleVoiceMute, end: native.endIncomingVoice,
                            playback: { native.toggleCallPlayback(for: display.id) },
                            roster: rosterCallID == display.id ? { openCallRoster(display.id) } : nil,
                            invite: native.groupVoiceInviteChat == nil ? nil : {
                                inviteToActiveGroup(display, native: native)
                            })
                    } else if let notice = native.incomingCallNotice {
                        IncomingCallBanner(name: native.incomingCallName(notice), video: notice.video,
                            answer: notice.canAnswer && native.voiceAnswerConfigured && native.callMicAllowed &&
                                native.decliningCall == nil ? {
                                    callConfirmation = .init(notice: notice, answer: true)
                                    confirmCallAction = true
                                } : nil,
                            decline: notice.canDecline && native.decliningCall == nil ? {
                                callConfirmation = .init(notice: notice, answer: false)
                                confirmCallAction = true
                            } : nil) {
                                native.hideIncomingCallNotice(notice.id)
                            }
                    } else if let notice = native.incomingConference {
                        let chat = native.conferenceChat(notice)
                        let name = chat.flatMap { item in native.inbox?.currentTitle(item) }
                        IncomingConferenceBanner(
                            group: name == notice.groupID ? nil : name,
                            caller: native.conferenceCallerName(notice),
                            join: native.canJoinConference(notice) ? {
                                conferenceConfirmation = notice
                                confirmConference = true
                            } : nil,
                            openGroup: chat == nil ? nil : {
                                guard let current = native.conferenceChat(notice), let inbox = native.inbox else { return }
                                conferenceChatRoute = .init(id: current.id, inbox: ObjectIdentifier(inbox))
                            },
                            hide: { native.hideConferenceNotice(notice) }
                        )
                    } else if scenePhase == .active, let notice = native.foregroundChatNotice,
                              let (inbox, chat, key) = native.foregroundChatNoticeTarget(notice) {
                        foregroundMessageBanner(native: native, notice: notice, name: inbox.currentTitle(chat),
                                                hideName: chat.id == inbox.currentTitle(chat),
                                                canReply: inbox.canReviewForegroundReply(key))
                    }
                    if native.decliningCall != nil {
                        ProgressView("正在处理拒接…").font(.footnote)
                            .padding(10).background(.regularMaterial, in: Capsule())
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            if let status = native?.callActionNotice { CallResultToast(text: status) }
        }
        .alert(callConfirmation?.answer == true
                            ? (callConfirmation?.notice.video == true ? AppLanguage.text("接听视频通话？") : AppLanguage.text("接听这通语音邀请？"))
                            : AppLanguage.text("拒接这通来电？"),
                            isPresented: $confirmCallAction, presenting: callConfirmation) { choice in
            Button(choice.answer ? AppLanguage.text("确认接听") : AppLanguage.text("确认拒接"), role: choice.answer ? nil : .destructive) {
                callConfirmation = nil
                if let native {
                    Task {
                        if choice.answer { native.answerIncomingVoice(choice.notice) }
                        else { await native.declineIncomingCall(choice.notice) }
                    }
                }
            }
            Button(AppLanguage.text("取消"), role: .cancel) { callConfirmation = nil }
        } message: { choice in
            let name = native?.incomingCallName(choice.notice) ?? AppLanguage.text("微信来电")
            Text(choice.answer
                 ? (choice.notice.video ? AppLanguage.text("call.incoming.answer.video", defaultValue: "\(name)。本机镜头和麦克风默认关闭，可在通话中手动开启。")
                    : AppLanguage.text("call.incoming.answer.audio", defaultValue: "\(name)。连接后麦克风默认静音，可手动开启。"))
                 : AppLanguage.text("call.incoming.decline", defaultValue: "\(name)。确认会向微信提交拒接；隐藏提示不会提交。"))
        }
        .alert("加入群通话？", isPresented: $confirmConference, presenting: conferenceConfirmation) { invite in
            Button("仅语音") {
                conferenceConfirmation = nil
                native?.joinConference(invite)
            }
            Button("加入并观看视频") {
                conferenceConfirmation = nil
                native?.joinConference(invite, video: true)
            }
            Button(AppLanguage.text("取消"), role: .cancel) { conferenceConfirmation = nil }
        } message: { invite in
            if let native, let chat = native.conferenceChat(invite),
               let inbox = native.inbox {
                Text(AppLanguage.text("call.group.join", defaultValue: "加入「\(inbox.currentTitle(chat))」的群通话。麦克风默认静音，不会开启摄像头。"))
            } else {
                Text("邀请已失效，不会加入通话。")
            }
        }
        .sheet(item: $conferenceChatRoute) { route in
            if let native, let inbox = native.inbox, ObjectIdentifier(inbox) == route.inbox,
               let group = inbox.knownGroupChat(route.id) {
                NavigationStack {
                    Conversation(chat: group, store: inbox, native: native)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { conferenceChatRoute = nil }
                            }
                        }
                }
            }
        }
        .onChange(of: native?.inbox.map(ObjectIdentifier.init)) { _, _ in
            messageNoticeRoute = nil
            quickReplyRoute = nil
            conferenceChatRoute = nil
            groupVoiceInviteRoute = nil
            rosterRoute = nil
        }
        .onChange(of: native?.voiceDisplay?.id) { _, id in
            if groupVoiceInviteRoute?.id != id { groupVoiceInviteRoute = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
            if event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                native?.endIncomingVoice()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                native?.endIncomingVoice()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification)) { event in
            native?.callCameraInterrupted(event.object as? AVCaptureSession)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification)) { event in
            native?.callCameraInterrupted(event.object as? AVCaptureSession)
        }
    }

    private func foregroundMessageBanner(native: NativeWorkspace, notice: NativeWorkspace.ForegroundChatNotice,
                                         name: String, hideName: Bool, canReply: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                guard scenePhase == .active, messageNoticeRoute == nil, quickReplyRoute == nil,
                      let (inbox, _, key) = native.foregroundChatNoticeTarget(notice) else { return }
                native.dismissForegroundChatNotice(notice.id)
                messageNoticeRoute = .init(id: notice.id, message: key, inbox: ObjectIdentifier(inbox))
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bubble.left.fill").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(AppLanguage.text("微信新消息")).font(.subheadline.weight(.semibold))
                        if !hideName { Text(verbatim: name).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .padding(.leading, 14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(AppLanguage.text("定位到原消息"))
            if canReply {
                Button {
                    guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                          quickReplyRoute == nil, messageNoticeRoute == nil,
                          let (inbox, _, key) = native.foregroundChatNoticeTarget(notice),
                          let lease = native.connectedInboxLease(store: inbox),
                          let review = inbox.reviewForegroundReply(key) else { return }
                    native.dismissForegroundChatNotice(notice.id)
                    quickReplyRoute = .init(review: review, inbox: ObjectIdentifier(inbox), lease: lease)
                } label: {
                    Image(systemName: "arrowshape.turn.up.left").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLanguage.text("快速回复"))
                .accessibilityHint(AppLanguage.text("打开回复框，不会立即发送"))
            }
            Button { native.dismissForegroundChatNotice(notice.id) } label: {
                Image(systemName: "xmark").font(.caption).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLanguage.text("关闭消息提醒"))
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 14)
    }

    private func inlineVideoControls(_ id: String) -> some View {
        HStack(spacing: 2) {
            VideoLayoutButton(title: AppLanguage.text("全屏"), systemImage: "arrow.up.left.and.arrow.down.right") {
                setVideoLayout(.fullscreen, for: id)
            }
            VideoLayoutButton(title: AppLanguage.text("缩到应用内小窗"), systemImage: "rectangle.on.rectangle") {
                setVideoLayout(.floating, for: id)
            }
        }
        .padding(.leading, 20).padding(.top, 6)
    }

}


@MainActor
private struct ForegroundQuickReplyPanel: View {
    let review: ForegroundReplyReview
    let scope: UUID
    let store: DemoStore
    let workspace: NativeWorkspace
    let dismiss: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var editing: Bool
    @State private var draft = ""
    @State private var sending: Task<Void, Never>?
    @State private var result: DeliveryPhase?
    @State private var notSubmitted = false
    @State private var expired = false

    private var target: Chat? {
        guard !expired, scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              workspace.connectedInboxLease(store: store) == scope,
              store.permitsForegroundReply(review) else { return nil }
        return store.foregroundChatAlertTarget(review.source)?.0
    }

    var body: some View {
        NavigationStack {
            Form {
                if let result {
                    Section {
                        Label(result.title, systemImage: result == .accepted ? "checkmark.circle" : "info.circle")
                    } footer: {
                        if result == .needsReview {
                            Text(AppLanguage.text("请在本机任务中核对发送状态。不会自动重发。"))
                        } else if result == .accepted {
                            Text(AppLanguage.text("已获服务端确认，不代表对方已收到或已读。"))
                        }
                    }
                } else if sending != nil {
                    ProgressView(AppLanguage.text("正在提交…"))
                } else if notSubmitted || target == nil {
                    ContentUnavailableView(AppLanguage.text("回复未提交"), systemImage: "bubble.left",
                                           description: Text(AppLanguage.text("原消息、会话或连接已变化，或回复已到期。")))
                } else if let target {
                    Section(target.group
                            ? AppLanguage.text("chat.quickReply.group", defaultValue: "收件人 · 群聊")
                            : AppLanguage.text("chat.quickReply.direct", defaultValue: "收件人 · 私聊")) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: target.title).font(.headline)
                            if target.title != target.id {
                                Text(verbatim: target.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section(AppLanguage.text("回复内容")) {
                        TextField(AppLanguage.text("输入回复"), text: $draft, axis: .vertical)
                            .lineLimit(3...8).focused($editing)
                    }
                    Section {
                        Button(AppLanguage.text("发送"), action: send).fontWeight(.semibold)
                            .disabled(ForegroundReplyReview.body(draft) == nil ||
                                      workspace.interactiveSendScope(store: store) != scope)
                    } footer: {
                        Text(AppLanguage.text("只发送文字，不引用原消息，也不改变未读状态。"))
                    }
                }
            }
            .privacySensitive()
            .navigationTitle(AppLanguage.text("快速回复"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(sending == nil && (result != nil || notSubmitted || target == nil) ? AppLanguage.text("关闭") : AppLanguage.text("取消"), action: dismiss)
                        .disabled(sending != nil)
                }
            }
        }
        .interactiveDismissDisabled(sending != nil)
        .onDisappear { sending?.cancel() }
        .task {
            do { try await ContinuousClock().sleep(until: review.deadline) } catch { return }
            expired = true
            draft = ""
        }
    }

    private func send() {
        guard sending == nil, target != nil, let body = ForegroundReplyReview.body(draft),
              workspace.interactiveSendScope(store: store) == scope else { return }
        editing = false
        sending = Task { @MainActor in
            let outcome = await workspace.submitForegroundReply(body, review: review, scope: scope, in: store)
            draft = ""
            result = outcome
            notSubmitted = outcome == nil
            sending = nil
        }
    }
}

@MainActor
private struct ConversationInbox: View {
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var categories: Set<ConversationCategory> = []
    @State private var metadataBusy = false
    @State private var metadataAttempted: Set<String> = []
    @State private var metadataNote: String?
    @State private var searchScope: InboxSearchScope = .all
    @State private var resultLimits: [SearchSection: Int] = [:]
    @State private var messageLimit = 20
    @State private var searchResult: (job: SearchJob, value: InboxSearchResults)?
    @State private var pinBusyChatID: String?
    @State private var pinNotice: String?
    @State private var confirmDeleteChat: Chat?
    @State private var deleteBusyChatID: String?
    @State private var deleteNotice: String?

    private struct SearchJob: Hashable {
        let request: InboxSearchRequest
        let store: ObjectIdentifier
        let revision: UUID
        let lease: UUID?
    }

    private var searchJob: SearchJob? {
        guard scenePhase == .active,
              let request = InboxSearchRequest(query, scope: searchScope, categories: categories, messageLimit: messageLimit)
        else { return nil }
        let lease = workspace?.connectedInboxLease(store: store)
        guard workspace == nil || workspace?.messageInboxForDisplay === store else { return nil }
        return .init(request: request, store: ObjectIdentifier(store), revision: store.inboxSearchRevision, lease: lease)
    }

    private enum SearchSection: Hashable {
        case contacts, groups, others, requests
    }

    var body: some View {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let job = searchJob
        List {
            if input.isEmpty {
                inboxRows
            } else if let term = InboxSearchScope.term(input) {
                searchScopeBar.listRowSeparator(.hidden)
                if let job, let searchResult, searchResult.job == job {
                    searchRows(term, results: searchResult.value)
                } else if job != nil {
                    ProgressView("正在搜索本机记录…")
                        .listRowSeparator(.hidden)
                }
            } else {
                ContentUnavailableView(AppLanguage.text("搜索词太长"), systemImage: "text.magnifyingglass",
                                       description: Text(AppLanguage.text("请试试姓名、微信号或一小段消息。")))
            }
        }
        .listStyle(.plain)
        .navigationTitle(MessageInboxTitle.text(unread: store.unreadCount,
                                                reconnecting: workspace?.messagesReconnecting == true))
        .toolbar {
            if let workspace {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        NewConversationPanel(store: store, workspace: workspace)
                    } label: {
                        Label(AppLanguage.text("新建聊天"), systemImage: "square.and.pencil")
                    }
                    .disabled(workspace.connectedInboxLease(store: store) == nil)
                }
            }
        }
        .searchable(text: $query, prompt: AppLanguage.text("搜索联系人、群聊、消息"))
        .searchSuggestions {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                NavigationLink {
                    LocalMentionHistory(store: store, workspace: workspace) { chat, key in
                        Conversation(chat: chat, store: store, native: workspace, initialSearchTarget: key)
                    }
                } label: {
                    Label(AppLanguage.text("群聊提及"), systemImage: "at.circle")
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .onChange(of: query) { _, newValue in
            resetSearchPages()
            if InboxSearchScope.term(newValue) == nil { searchScope = .all }
        }
        .onChange(of: searchScope) { _, _ in resetSearchPages() }
        .onChange(of: categories) { _, _ in messageLimit = 20 }
        .refreshable {
            if let workspace {
                if workspace.canRestoreFromForeground {
                    await workspace.resume()
                } else {
                    await workspace.refresh()
                }
                await loadMetadata(retry: true)
            } else {
                store.refresh()
            }
        }
        .task { await loadMetadata() }
        .task(id: job) {
            guard !Task.isCancelled else { return }
            searchResult = nil
            guard let job else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let value = await store.searchInboxInBackground(job.request, revision: job.revision) { searchJob == job }
            guard !Task.isCancelled, searchJob == job, let value else { return }
            searchResult = (job, value)
        }
        .alert(
            AppLanguage.text("置顶状态"),
            isPresented: Binding(
                get: { pinNotice != nil },
                set: { if !$0 { pinNotice = nil } }
            )
        ) {
            Button(AppLanguage.text("知道了"), role: .cancel) { pinNotice = nil }
        } message: {
            Text(pinNotice ?? "")
        }
        .confirmationDialog(
            confirmDeleteChat.map { "删除与「\(store.currentTitle($0))」的会话？" } ?? "删除会话？",
            isPresented: Binding(
                get: { confirmDeleteChat != nil },
                set: { if !$0 { confirmDeleteChat = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let chat = confirmDeleteChat {
                Button("删除会话并清理记录与媒体", role: .destructive) {
                    confirmDeleteChat = nil
                    Task { await performDeleteConversation(chat) }
                }
            }
            Button(AppLanguage.text("取消"), role: .cancel) { confirmDeleteChat = nil }
        } message: {
            Text("将清除该会话的全部本机聊天记录及已保存的图片、视频、语音、文件等媒体缓存，此操作无法恢复。")
        }
        .alert(
            AppLanguage.text("删除会话"),
            isPresented: Binding(
                get: { deleteNotice != nil },
                set: { if !$0 { deleteNotice = nil } }
            )
        ) {
            Button(AppLanguage.text("知道了"), role: .cancel) { deleteNotice = nil }
        } message: {
            Text(deleteNotice ?? "")
        }
    }

    @ViewBuilder
    private var inboxRows: some View {
        let listing = store.conversationListing("", categories: categories)
        if workspace == nil {
            InboxOverview(store: store)
                .listRowSeparator(.hidden)
                .listRowInsets(.init(top: 5, leading: 16, bottom: 6, trailing: 16))
        } else if store.storageSpaceShortage || store.status == .storageLimit {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.storageSpaceShortage ? AppLanguage.text("iPhone 存储空间不足")
                         : AppLanguage.text("本机收件箱暂时无法继续写入")).font(.subheadline.weight(.semibold))
                    Text(store.storageSpaceShortage ? AppLanguage.text("请释放空间后重试。现有消息和同步进度均已保留。")
                         : AppLanguage.text("现有消息和同步进度均已保留。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "internaldrive").foregroundStyle(.orange)
            }
            .padding(.vertical, 5)
            if let workspace {
                Button {
                    Task { await workspace.refresh() }
                } label: {
                    Label("重试同步", systemImage: "arrow.clockwise")
                }
                .disabled(workspace.syncing)
            }
        } else if let workspace, store.moreMessagesPending {
            if workspace.syncing {
                ProgressView(AppLanguage.text("正在接着同步…"))
                    .frame(minHeight: 44)
            } else {
                Button {
                    Task { await workspace.refresh() }
                } label: {
                    Label(store.status == .failed ? AppLanguage.text("重试同步 · 已保存的进度不变") : AppLanguage.text("继续同步剩余消息"),
                          systemImage: "arrow.clockwise")
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
        }
        if let workspace, (store.status == .failed || store.status == .storageLimit),
           let diagnostic = workspace.receiveDiagnostic {
            LabeledContent("诊断代码") { Text(verbatim: diagnostic).monospaced() }
                .font(.footnote)
        }
        filters(listing)
            .listRowSeparator(.hidden)
            .listRowInsets(.init(top: 3, leading: 16, bottom: 4, trailing: 8))
        if let workspace, let helper = store.fileTransferConversation, store.canMessageIdentity(helper.id),
           !listing.chats.contains(where: \.isFileTransfer) {
            NavigationLink {
                Conversation(chat: helper, store: store, native: workspace)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLanguage.text("文件传输助手")).font(.subheadline.weight(.semibold))
                        Text(AppLanguage.text("给自己的微信账号发送文件和消息"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: helper.symbol).foregroundStyle(.tint)
                }
                .frame(minHeight: 44)
            }
            .accessibilityHint(AppLanguage.text("打开会话，不会自动发送"))
        }
        if let workspace, listing.unclassifiedCount > 0, !categories.isDisjoint(with: [.official, .service]) {
            Button {
                Task { await loadMetadata(retry: true) }
            } label: {
                if metadataBusy {
                    ProgressView(AppLanguage.text("正在核对账号资料…"))
                } else {
                    Label(metadataNote ?? AppLanguage.text("补充公众号和服务号资料"), systemImage: "arrow.clockwise")
                }
            }
            .font(.footnote)
            .disabled(metadataBusy || workspace.syncing)
        }
        conversationRows(listing)
        if listing.chats.isEmpty {
            emptyState.listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func searchRows(_ term: String, results: InboxSearchResults) -> some View {
        directoryResults(results.contacts, as: .contacts, title: AppLanguage.text("通讯录"), subtitle: AppLanguage.text("联系人资料"))
        directoryResults(results.groups, as: .groups, title: AppLanguage.text("群聊"), subtitle: AppLanguage.text("打开群聊"))
        if searchScope.includes(.messages) {
            if !categories.isEmpty {
                Button {
                    categories = []
                } label: {
                    let choices = ConversationCategory.allCases.filter { categories.contains($0) }.map(\.title)
                    let names = ListFormatter.localizedString(byJoining: choices)
                    Label(AppLanguage.text("chat.search.category", defaultValue: "聊天记录范围：\(names) · 清除"),
                          systemImage: "line.3.horizontal.decrease.circle")
                }
                .font(.footnote)
            }
            messageResults(results.messages, count: results.messageCount)
        }
        directoryResults(results.others, as: .others, title: AppLanguage.text("其他会话"), subtitle: AppLanguage.text("来自本机聊天记录"))
        if let workspace, !results.requests.isEmpty {
            Section(AppLanguage.text("chat.search.requests", defaultValue: "好友申请 · \(results.requests.count)")) {
                ForEach(results.requests.prefix(limit(for: .requests))) { result in
                    NavigationLink {
                        IncomingFriendDetail(peer: result.peer, workspace: workspace, store: store)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: result.peer).font(.subheadline.weight(.semibold))
                                Text(verbatim: result.greeting.isEmpty ? AppLanguage.text("查看好友申请") : result.greeting)
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                            }
                        } icon: {
                            Image(systemName: "person.crop.circle.badge.plus").foregroundStyle(.teal)
                        }
                    }
                }
                moreRows(.requests, count: results.requests.count, title: AppLanguage.text("好友申请"))
            }
        }
        if results.isEmpty {
            ContentUnavailableView(AppLanguage.text("未找到本机结果"), systemImage: "magnifyingglass",
                                   description: Text(AppLanguage.text("可以切换分类，或试试其他关键词。")))
                .listRowSeparator(.hidden)
        }
        if searchScope.includes(.others), let workspace, workspace.phase == .connected,
           workspace.inbox === store, FriendDiscovery.validQuery(term) {
            Section {
                NavigationLink {
                    FriendRequestPanel(workspace: workspace, store: store, initialQuery: term)
                } label: {
                    Label(AppLanguage.text("在微信中查找账号"), systemImage: "person.badge.plus")
                }
            } footer: {
                Text(AppLanguage.text("搜索词不会自动发送给微信。联机查找需在下一页确认。"))
            }
        }
    }

    private var searchScopeBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(InboxSearchScope.allCases) { scope in
                    Button {
                        searchScope = scope
                    } label: {
                        Text(scope.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(scope == searchScope ? Color.teal : Color.primary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(scope == searchScope ? Color.teal.opacity(0.16) : Color.secondary.opacity(0.09), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(scope == searchScope ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLanguage.text("搜索范围"))
    }

    @ViewBuilder
    private func directoryResults(_ rows: [Chat], as section: SearchSection, title: String, subtitle: String) -> some View {
        if !rows.isEmpty {
            Section("\(title) · \(rows.count)") {
                ForEach(rows.prefix(limit(for: section))) { chat in
                    NavigationLink {
                        if section == .contacts {
                            DirectoryDetail(chat: chat, store: store, workspace: workspace)
                        } else {
                            Conversation(chat: chat, store: store, native: workspace)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Avatar(chat: chat, size: 36, store: store, workspace: workspace)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: chat.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(chat.isFileTransfer ? AppLanguage.text("给自己的微信账号发送文件和消息") : subtitle)
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                moreRows(section, count: rows.count, title: title)
            }
        }
    }

    @ViewBuilder
    private func messageResults(_ hits: [ConversationSearchHit], count: Int) -> some View {
        if !hits.isEmpty {
            Section(AppLanguage.text("chat.search.messages", defaultValue: "聊天记录 · \(count)")) {
                ForEach(hits) { result in
                    NavigationLink {
                        Conversation(chat: result.chat, store: store, native: workspace, initialSearchTarget: result.id)
                    } label: {
                        ConversationSearchRow(result: result, store: store, workspace: workspace)
                    }
                    .accessibilityHint(AppLanguage.text("在聊天中定位这条消息"))
                }
                if hits.count < count {
                    Button(AppLanguage.text("显示更多聊天记录")) { messageLimit = hits.count + min(20, count - hits.count) }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func moreRows(_ section: SearchSection, count: Int, title: String) -> some View {
        if limit(for: section) < count {
            Button(AppLanguage.text("chat.search.more", defaultValue: "显示更多\(title)")) { resultLimits[section] = min(count, limit(for: section) + 12) }
                .font(.subheadline.weight(.semibold))
        }
    }

    private func limit(for section: SearchSection) -> Int { resultLimits[section] ?? 12 }

    private func resetSearchPages() {
        resultLimits = [:]
        messageLimit = 20
    }

    private func conversationRows(_ listing: ConversationListing) -> some View {
        ForEach(listing.chats) { chat in
            NavigationLink {
                Conversation(chat: chat, store: store, native: workspace)
            } label: {
                ChatRow(chat: chat, latest: listing.latest[chat.id], unread: store.unread(in: chat.id),
                        pinned: store.isPinned(chat.id), muted: store.isMuted(chat.id),
                        store: store, workspace: workspace)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if workspace == nil, store.unread(in: chat.id) > 0 {
                    Button { store.markRead(chat.id) } label: {
                        Label(AppLanguage.text("标为已读"), systemImage: "checkmark.bubble")
                    }
                    .tint(.teal)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if workspace == nil {
                    Button { store.togglePin(chat.id) } label: {
                        Label(store.isPinned(chat.id) ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶"),
                              systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin")
                    }
                    .tint(.indigo)
                } else if let workspace, store.canMessageIdentity(chat.id) {
                    Button {
                        Task { await toggleLivePin(for: chat.id, workspace: workspace) }
                    } label: {
                        Label(store.isPinned(chat.id) ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶"),
                              systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin")
                    }
                    .tint(.indigo)
                    .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                }
            }
            .contextMenu {
                if workspace == nil {
                    Button {
                        store.togglePin(chat.id)
                    } label: {
                        Label(store.isPinned(chat.id) ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶聊天"),
                              systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin")
                    }
                } else if let workspace, store.canMessageIdentity(chat.id) {
                    Button {
                        Task { await toggleLivePin(for: chat.id, workspace: workspace) }
                    } label: {
                        Label(store.isPinned(chat.id) ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶聊天"),
                              systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin")
                    }
                    .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                }
                Divider()
                Button(role: .destructive) {
                    confirmDeleteChat = chat
                } label: {
                    Label(AppLanguage.text("删除会话"), systemImage: "trash")
                }
                .disabled(deleteBusyChatID != nil)
            }
        }
    }

    @MainActor
    private func performDeleteConversation(_ chat: Chat) async {
        guard deleteBusyChatID == nil else { return }
        deleteBusyChatID = chat.id
        defer { deleteBusyChatID = nil }
        if let workspace {
            do {
                try await workspace.deleteConversation(chat.id, store: store)
            } catch {
                deleteNotice = AppLanguage.text("当前正在同步或发送消息，暂时无法删除该会话，请稍后重试。")
            }
        } else {
            store.deleteLocalConversation(chat.id)
        }
    }

    @MainActor
    private func toggleLivePin(for chatID: String, workspace: NativeWorkspace) async {
        guard pinBusyChatID == nil,
              workspace.phase == .connected,
              workspace.inbox === store,
              store.canMessageIdentity(chatID)
        else { return }
        pinBusyChatID = chatID
        defer { pinBusyChatID = nil }
        guard let baseline = try? await workspace.loadThreadPreferences(chatID),
              baseline.supports(.pin)
        else {
            pinNotice = AppLanguage.text("当前暂不支持修改该会话的置顶状态，请确认连接正常后重试。")
            return
        }
        let currentPinned = baseline.value(.pin) ?? store.isPinned(chatID)
        let target = !currentPinned
        let result = await store.changeThreadPreference(
            .pin,
            to: target,
            from: baseline,
            permitted: { workspace.phase == .connected && workspace.inbox === store },
            using: workspace
        )
        if result.status != .confirmed {
            pinNotice = result.status == .needsReview
                ? AppLanguage.text("置顶修改结果待核对，请稍后刷新查看。")
                : AppLanguage.text("置顶设置未能完成，请稍后重试。")
        }
    }

    private func filters(_ listing: ConversationListing) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(AppLanguage.text("全部"), count: listing.totalUnread, selected: categories.isEmpty) {
                    categories = []
                }
                ForEach(ConversationCategory.allCases) { category in
                    chip(category.title, count: listing.unread[category, default: 0], selected: categories.contains(category)) {
                        if categories.remove(category) == nil { categories.insert(category) }
                    }
                }
            }
            .padding(.trailing, 8)
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppLanguage.text("会话分类，可多选"))
    }

    private func chip(_ title: String, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.teal.opacity(0.16), in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(selected ? Color.teal : Color.primary)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(selected ? Color.teal.opacity(0.16) : Color.secondary.opacity(0.09), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(AppLanguage.text("chat.unread", defaultValue: "\(count) 条未读"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var emptyState: some View {
        if !categories.isEmpty {
            ContentUnavailableView {
                Label(AppLanguage.text("没有符合筛选条件的会话"), systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button(AppLanguage.text("清除分类")) { categories = [] }
            }
        } else if workspace?.syncing == true {
            ProgressView(AppLanguage.text("正在同步会话…"))
        } else if store.status == .failed {
            ContentUnavailableView(AppLanguage.text("同步未完成"), systemImage: "tray", description: Text(AppLanguage.text("下拉重试。")))
        } else {
            ContentUnavailableView(AppLanguage.text("暂无会话"), systemImage: "tray")
        }
    }

    private func loadMetadata(retry: Bool = false) async {
        guard let workspace, !metadataBusy, !Task.isCancelled else { return }
        var peers = store.pendingConversationMetadata(excluding: metadataAttempted)
        if peers.isEmpty && retry {
            metadataAttempted.removeAll()
            peers = store.pendingConversationMetadata()
        }
        guard !peers.isEmpty else { return }
        metadataBusy = true
        defer { metadataBusy = false }
        let attempted = await workspace.refreshConversationMetadata(peers, for: store)
        guard !Task.isCancelled else { return }
        metadataAttempted.formUnion(attempted)
        if store.pendingConversationMetadata().isEmpty {
            metadataNote = nil
        } else if retry {
            metadataNote = attempted.isEmpty ? AppLanguage.text("资料暂未更新，轻点重试") : AppLanguage.text("还有账号资料未核实，继续查询")
        }
    }
}

private extension InboxSearchScope {
    var title: String {
        switch self {
        case .all: AppLanguage.text("全部")
        case .contacts: AppLanguage.text("联系人")
        case .groups: AppLanguage.text("群聊")
        case .messages: AppLanguage.text("消息")
        case .others: AppLanguage.text("其他")
        }
    }
}

private struct ConversationSearchRow: View {
    let result: ConversationSearchHit
    let store: DemoStore
    let workspace: NativeWorkspace?

    private var snippet: AttributedString {
        var text = AttributedString(result.snippet.before)
        var match = AttributedString(result.snippet.match)
        match.foregroundColor = .teal
        match.inlinePresentationIntent = .stronglyEmphasized
        text += match
        text += AttributedString(result.snippet.after)
        return text
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Avatar(chat: result.chat, size: 36, store: store, workspace: workspace)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(result.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(result.timestamp, format: .dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text(snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(minHeight: 48)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private extension ConversationCategory {
    var title: String {
        switch self {
        case .direct: AppLanguage.text("私聊")
        case .group: AppLanguage.text("群聊")
        case .official: AppLanguage.text("公众号")
        case .service: AppLanguage.text("服务号")
        }
    }
}

private struct InboxOverview: View {
    let store: DemoStore

    private var subtitle: String {
        if store.status == .failed { return AppLanguage.text("请重试，已有记录未改动") }
        if store.unreadCount > 0 { return AppLanguage.text("chat.unread.demo", defaultValue: "\(store.unreadCount) 条未读 · 本机样本") }
        return AppLanguage.text("下拉刷新本机样本，不连接微信")
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(store.status.title, systemImage: "tray")
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button { store.refresh() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .background(.teal.opacity(0.13), in: Circle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(AppLanguage.text("同步演示消息"))
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 13)
        .background {
            RoundedRectangle(cornerRadius: 18)
                .fill(.linearGradient(
                    colors: [.teal.opacity(0.13), .mint.opacity(0.06)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
        }
    }
}

@MainActor
struct Avatar: View {
    let chat: Chat
    var size: CGFloat = 46
    var store: DemoStore? = nil
    var workspace: NativeWorkspace? = nil
    var room: String? = nil
    @State private var loaded: (identity: String, image: UIImage)?

    private var color: Color {
        switch chat.tint {
        case 1: .indigo
        case 2: .blue
        case 3: .orange
        default: .teal
        }
    }

    var body: some View {
        let identity = "\(workspace?.account ?? "")|\(room ?? "")|\(chat.id)"
        let request = store.flatMap { workspace?.avatarRequest(peer: chat.id, room: room, store: $0) }
        let displayImage = (loaded?.identity == identity ? loaded?.image : nil)
            ?? store.flatMap { workspace?.cachedAvatarForDisplay(peer: chat.id, room: room, store: $0) }
        let shape = RoundedRectangle(cornerRadius: size * 0.29)
        return Group {
            if let displayImage {
                Image(uiImage: displayImage).resizable().scaledToFill()
            } else {
                Image(systemName: chat.symbol)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
            .frame(width: size, height: size)
            .background(color.opacity(0.14), in: shape)
            .clipShape(shape)
            .accessibilityHidden(true)
            .task(id: "\(identity)|\(request?.epoch.uuidString ?? "offline")") {
                guard !Task.isCancelled else { return }
                if loaded?.identity != identity { loaded = nil }
                if loaded == nil, let store, let workspace,
                   let cached = workspace.cachedAvatarForDisplay(peer: chat.id, room: room, store: store) {
                    loaded = (identity, cached)
                }
                guard let request, let workspace, let store else { return }
                if let image = workspace.cachedAvatar(request, store: store) {
                    loaded = (identity, image)
                }
                while !Task.isCancelled,
                      workspace.avatarRequest(peer: chat.id, room: room, store: store) == request {
                    let result = await workspace.loadAvatar(request, store: store)
                    guard !Task.isCancelled,
                          workspace.avatarRequest(peer: chat.id, room: room, store: store) == request else { return }
                    if let image = result.image { loaded = (identity, image) }
                    do { try await Task.sleep(for: result.refreshAfter) }
                    catch { return }
                }
            }
    }
}

private struct ChatRow: View {
    @Environment(\.timeZone) private var timeZone
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let chat: Chat
    let latest: ChatMessage?
    let unread: Int
    let pinned: Bool
    var muted = false
    let store: DemoStore
    let workspace: NativeWorkspace?

    private var semantics: String {
        let labels = [
            pinned ? AppLanguage.text("已置顶") : nil,
            muted ? AppLanguage.text("消息免打扰") : nil,
            unread > 0 ? AppLanguage.text("chat.unread", defaultValue: "\(unread) 条未读") : nil,
        ]
        return ListFormatter.localizedString(byJoining: labels.compactMap { $0 })
    }

    var body: some View {
        HStack(spacing: 12) {
            Avatar(chat: chat, store: store, workspace: workspace)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(store.currentTitle(chat))
                        .font(.body.weight(unread > 0 ? .bold : .semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    if muted {
                        Image(systemName: "bell.slash")
                            .font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    Spacer()
                    if let latest, !dynamicTypeSize.isAccessibilitySize {
                        latestTimestamp(latest.date).fixedSize(horizontal: true, vertical: false)
                    }
                }
                if let latest, dynamicTypeSize.isAccessibilitySize { latestTimestamp(latest.date) }
                HStack {
                    if store.savedComposerDraft(in: chat.id) != nil {
                        Text(AppLanguage.text("草稿"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    let body = latest.map { store.isRecalled($0.serviceKey) ? AppLanguage.text("消息已撤回") : $0.body }
                    Text(verbatim: WeChatEmojiDisplay.bundled.render(body ?? AppLanguage.text("暂无消息")))
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : String(unread))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.teal.opacity(0.23), in: Capsule())
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityValue(semantics)
        .onAppear { workspace?.prioritizeContactName(chat, in: store) }
    }

    private func latestTimestamp(_ date: Date) -> some View {
        Text(date, format: ConversationTimestamp.style(in: timeZone))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}
