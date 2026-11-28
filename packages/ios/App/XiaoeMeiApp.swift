import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import UniformTypeIdentifiers
import UserNotifications

#if OFFLINE_UI_TEST_HOST
private final class UITestInboxPersistence: InboxPersistence {
    private var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}
#endif

@main
@MainActor
struct XiaoeMeiApp: App {
    private let startupUptime = ProcessInfo.processInfo.systemUptime
    @State private var firstInterfaceSeconds: TimeInterval?
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system.rawValue
    @State private var store = makeInbox()
    @State private var connection = AccountConnection(driver: FixtureSessionDriver())
    @State private var native = offlineUITest ? nil : NativeWorkspace.provisioned()
    @State private var directAccounts = offlineUITest ? [] : NativeWorkspace.configuredPhoneAccounts()
    @State private var setupDirect = false
    @State private var setupOwner: NativeWorkspace?
    @State private var directNotice: DirectNotice?
    @State private var incomingChatLink: LocalChatLink?
    @State private var unreadBadge = HomeUnreadBadgeUpdater {
        try? await UNUserNotificationCenter.current().setBadgeCount($0)
    }

    #if OFFLINE_UI_TEST_HOST
    private static let offlineUITest = true
    #else
    private static let offlineUITest = false
    #endif

    private static func makeInbox() -> DemoStore {
        #if OFFLINE_UI_TEST_HOST
        return DemoStore(source: FixturePacketSource(), disk: UITestInboxPersistence())
        #else
        return DemoStore()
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
            RootView(store: store, connection: connection, native: native, directAccounts: directAccounts,
                     firstInterfaceSeconds: firstInterfaceSeconds,
                     configureDirect: configureDirect, selectDirect: selectDirect,
                     refreshDirect: refreshDirect, removeDirect: removeDirect,
                     renameDirect: renameDirect,
                     changeDirectDeepSeek: changeDirectDeepSeek,
                     changeDirectWebhook: changeDirectWebhook,
                     incomingChatLink: $incomingChatLink,
                     appearance: Binding(get: { AppAppearance(saved: appearance) }, set: { appearance = $0.rawValue }))
                .id(native.map(ObjectIdentifier.init))
                .onAppear {
                    if firstInterfaceSeconds == nil {
                        firstInterfaceSeconds = ProcessInfo.processInfo.systemUptime - startupUptime
                    }
                    if !Self.offlineUITest { _ = LocalDiskWriteReports.shared }
                }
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
                .onOpenURL { url in
                    guard !Self.offlineUITest else { return }
                    if !setupDirect, incomingChatLink == nil, let link = LocalChatLink(url) {
                        incomingChatLink = link
                    }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    guard !Self.offlineUITest else { return }
                    if phase == .active {
                        if native == nil, !setupDirect { native = NativeWorkspace.provisioned() }
                        directAccounts = NativeWorkspace.configuredPhoneAccounts()
                    }
                    native?.setForeground(phase == .active && !setupDirect, suspendingScene: phase != .active)
                    if phase == .background {
                        incomingChatLink = nil
                        let shortcutDrafts = ShortcutDraftInbox.shared
                        if let draft = shortcutDrafts.draft { shortcutDrafts.cancel(draft.id) }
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
                    guard !Self.offlineUITest, scenePhase == .active, !setupDirect else { return }
                    if native == nil {
                        native = NativeWorkspace.provisioned()
                        directAccounts = NativeWorkspace.configuredPhoneAccounts()
                        native?.setForeground(true)
                    }
                    native?.protectedDataDidUnlock()
                }
                .preferredColorScheme(AppAppearance(saved: appearance).preferredScheme)
        }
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
            directNotice = .init(title: String(localized: "未能切换账号"), text: String(localized: "请确认设备已解锁，且当前账号已断开。"))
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
            let drafts = ShortcutDraftInbox.shared
            if next?.account != previous.account, let draft = drafts.draft, draft.account == previous.account {
                drafts.cancel(draft.id)
            }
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
                directNotice = .init(title: "无法移除直连配置", text: "请确认设备已解锁且微信连接已断开。聊天记录未删除。")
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
                        directNotice = .init(title: String(localized: "微信地址已更新"), text: String(localized: "保留了本机授权。已有有效授权时会自动恢复连接。"))
                    }
                } else if scenePhase == .active {
                    directNotice = .init(title: String(localized: "地址没有变化"), text: String(localized: "原配置和本机授权保持不变。"))
                }
            } catch {
                if native === workspace, scenePhase == .active {
                    directNotice = .init(title: String(localized: "未能更新微信地址"), text: String(localized: "原配置和授权保持不变。请检查网络后再试；不会自动重连。"))
                }
            }
        }
    }

    private func changeDirectDeepSeek(_ enabled: Bool, from expected: NativeWorkspace) {
        guard native === expected, scenePhase == .active, expected.canRemovePhoneSetup else { return }
        Task {
            do {
                if let replacement = try await expected.configureDirectDeepSeek(enabled) {
                    guard native === expected else { return }
                    useWorkspace(replacement)
                }
                guard scenePhase == .active else { return }
                directNotice = enabled
                    ? .init(title: String(localized: "DeepSeek 接入已准备"), text: String(localized: "未测试接口或上传聊天。请手动连接微信，再到「定时聊天摘要 → 摘要模型」配置密钥和授权规则。"))
                    : .init(title: String(localized: "已暂停 DeepSeek 接入"), text: String(localized: "不会再向该地址发送摘要。已有密钥和规则保留；恢复接入后，原先授权的规则可继续。"))
            } catch {
                if native === expected, scenePhase == .active {
                    directNotice = .init(title: String(localized: "未能更新 DeepSeek 接入"), text: String(localized: "原有地址、微信授权和摘要规则保持不变。请确认设备已解锁、微信已断开，再试一次。"))
                }
            }
        }
    }

    private func changeDirectWebhook(_ url: String?, from expected: NativeWorkspace) async throws {
        guard native === expected, scenePhase == .active, expected.canRemovePhoneSetup else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        guard let replacement = try await expected.configureDirectWebhook(url), native === expected else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        useWorkspace(replacement)
        if scenePhase == .active {
            directNotice = url == nil
                ? .init(title: "已移除 Webhook 接收地址", text: "保留本机记录和微信转发设置。")
                : .init(title: "Webhook 地址已准备", text: "没有发送测试或聊天。请手动连接微信，再到「关键词转发」重新核对并启用规则。")
        }
    }
}

@MainActor
private struct RootView: View {
    private enum WorkspaceTab: Hashable { case messages, contacts, settings }
    @State private var selectedWorkspaceTab: WorkspaceTab = .messages
    let store: DemoStore
    let connection: AccountConnection
    let native: NativeWorkspace?
    let directAccounts: [DirectPhoneAccountEntry]
    let firstInterfaceSeconds: TimeInterval?
    let configureDirect: () -> Void
    let selectDirect: (String, NativeWorkspace) -> Void
    let refreshDirect: () -> Void
    let removeDirect: () -> Void
    let renameDirect: (DirectPhoneAccountEntry, String, NativeWorkspace) throws -> Void
    let changeDirectDeepSeek: (Bool, NativeWorkspace) -> Void
    let changeDirectWebhook: (String?, NativeWorkspace) async throws -> Void
    @Binding var incomingChatLink: LocalChatLink?
    @Binding var appearance: AppAppearance
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmReset = false
    @State private var requestingBadgePermission = false
    @State private var badgePermissionDenied = false
    @State private var confirmRemoveDirect = false
    @State private var confirmRefreshDirect = false
    @State private var confirmDirectDeepSeek = false
    @State private var callConfirmation: CallConfirmation?
    @State private var confirmCallAction = false
    @State private var conferenceChatRoute: ConferenceChatRoute?
    @State private var conferenceConfirmation: ForegroundCallNotices.Conference?
    @State private var confirmConference = false
    @State private var groupVoiceInviteRoute: GroupVoiceInviteRoute?
    @State private var rosterRoute: CallRosterRoute?
    @State private var videoPresentation = VideoCallPresentation()
    @State private var shortcutDraftRoute: ShortcutDraftRoute?
    @State private var messageNoticeRoute: MessageNoticeRoute?
    @State private var quickReplyRoute: QuickReplyRoute?
    @State private var localChatRoute: LocalChatRoute?
    @State private var localChatLinkUnavailable = false
    @State private var failedNoticeSetting = false
    @State private var summaryBoard: LocalScheduledSummary?
    private let shortcutDrafts = ShortcutDraftInbox.shared

    private struct ShortcutDraftRoute: Identifiable {
        let id: UUID
        let origin: ShortcutDraftInbox.Origin
    }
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

    private struct LocalChatRoute: Identifiable {
        let id = UUID()
        let destination: LocalChatDestination
        let inbox: ObjectIdentifier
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
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    shortcutDraftBanner
                    localChatLinkBanner
                }
            }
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
            .sheet(item: $shortcutDraftRoute) { route in
                if let native {
                    ShortcutDraftPanel(draftID: route.id, workspace: native, inbox: shortcutDrafts, origin: route.origin) {
                        AuthorizedSessionPanel(workspace: native)
                    }
                }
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
                    ContentUnavailableView(String(localized: "原消息已不可查看"), systemImage: "bubble.left")
                }
            }
            .sheet(item: $quickReplyRoute) { route in
                if let native, let inbox = liveInbox, ObjectIdentifier(inbox) == route.inbox,
                   native.connectedInboxLease(store: inbox) == route.lease {
                    ForegroundQuickReplyPanel(review: route.review, scope: route.lease, store: inbox, workspace: native) {
                        quickReplyRoute = nil
                    }
                } else {
                    ContentUnavailableView(String(localized: "回复已不可提交"), systemImage: "lock")
                }
            }
            .sheet(item: $localChatRoute) { route in
                NavigationStack {
                    Group {
                        if scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                           let native, let inbox = liveInbox, ObjectIdentifier(inbox) == route.inbox,
                           let chat = route.destination.resolve(in: inbox) {
                            Conversation(chat: chat, store: inbox, native: native,
                                         initialSearchTarget: route.destination.key, localLinkKind: route.destination.kind)
                        } else {
                            ContentUnavailableView("本机链接已不可打开", systemImage: "lock")
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { localChatRoute = nil }
                        }
                    }
                }
            }
            .alert("本机链接已不可打开", isPresented: $localChatLinkUnavailable) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请确认是在生成链接的 iPhone 和微信账号上打开。原消息可能已撤回或不在本机。")
            }
            .task(id: shortcutDrafts.draft?.id) {
                guard let draft = shortcutDrafts.draft else { return }
                do { try await ContinuousClock().sleep(until: draft.deadline) } catch { return }
                shortcutDrafts.expire(draft.id)
            }
            .task(id: savedAuthorizationRefresh) {
                guard savedAuthorizationRefresh != nil else { return }
                await native?.readRememberedLogin()
            }
            .task(id: scenePhase == .active ? liveInbox.map(ObjectIdentifier.init) : nil) {
                await trackLocalSummaries()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    shortcutDraftRoute = nil
                    messageNoticeRoute = nil
                    quickReplyRoute = nil
                    localChatRoute = nil
                }
            }
    }

    @ViewBuilder private var localChatLinkBanner: some View {
        if scenePhase == .active, let link = incomingChatLink, localChatRoute == nil {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机聊天链接").font(.subheadline.weight(.semibold))
                    if liveInbox == nil {
                        Text("请先手动连接微信").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if liveInbox != nil {
                    Button("打开") { openLocalChatLink(link) }
                        .buttonStyle(.bordered)
                }
                Button { incomingChatLink = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭本机聊天链接")
            }
            .padding(.leading, 16)
            .frame(minHeight: 48)
            .background(.regularMaterial)
        }
    }

    private func openLocalChatLink(_ link: LocalChatLink) {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              incomingChatLink == link, localChatRoute == nil, let inbox = liveInbox else { return }
        incomingChatLink = nil
        guard let key = LocalChatLinkKey.get(creating: false),
              let destination = link.open(key: key), destination.resolve(in: inbox) != nil else {
            localChatLinkUnavailable = true
            return
        }
        localChatRoute = .init(destination: destination, inbox: ObjectIdentifier(inbox))
    }

    private func trackLocalSummaries() async {
        guard scenePhase == .active, let native, let inbox = liveInbox else { return }
        guard let board = try? LocalScheduledSummary.open(account: native.account) else { return }
        summaryBoard = board
        defer { if summaryBoard === board { summaryBoard = nil } }
        let allowed = {
            self.scenePhase == .active && self.liveInbox === inbox && self.summaryBoard === board
        }
        while !Task.isCancelled, allowed() {
            let now = Date.now
            let planFor = { (rule: LocalSummaryRule) in
                SummaryGenerationPlan.select(rule: rule, board: board, store: inbox, workspace: native, allowed: allowed)
            }
            if let scope = native.summaryDeliveryScope(store: inbox),
               let rule = board.dueRule(store: inbox, now: now, ready: { planFor($0) != nil }),
               let plan = planFor(rule),
               let job = await board.runDue(ruleID: rule.id, store: inbox, permitted: plan.permitted,
                                            generate: plan.generate, now: now) {
                await board.deliver(job, store: inbox, permitted: {
                    plan.permitted() && native.summaryDeliveryScope(store: inbox) == scope
                }, send: { intent, permits in
                    await native.submitSummaryDelivery(intent, scope: scope, store: inbox, permits: permits)
                })
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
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
        @ViewBuilder content: (DemoStore, NativeWorkspace?) -> Content
    ) -> some View {
        if let native {
            if let inbox = liveInbox {
                NavigationStack { content(inbox, native) }
                    .id(ObjectIdentifier(inbox))
            } else {
                NavigationStack {
                    PhoneConnectionGate(title: title, symbol: symbol, entry: accountEntry, workspace: native) {
                        openVerifiedInbox(for: native)
                    }
                }
            }
        } else {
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
        }
    }

    @ViewBuilder private var shortcutDraftBanner: some View {
        if scenePhase == .active, let draft = shortcutDrafts.draft, draft.account == native?.account,
           draft.deadline > .now, draft.permitsSource(), shortcutDraftRoute == nil {
            Button {
                shortcutDraftRoute = .init(id: draft.id, origin: draft.origin)
            } label: {
                HStack(spacing: 10) {
                    Label(draft.origin == .summary ? String(localized: "摘要发送草稿待确认") : String(localized: "快捷指令草稿待确认"),
                          systemImage: "square.and.pencil").font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(.regularMaterial)
            .accessibilityHint("打开草稿，不会发送")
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
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
                settings = await center.notificationSettings()
            }
            guard !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable,
                  liveInbox === inbox, native.connectedInboxLease(store: inbox) == lease else { return }
            guard settings.badgeSetting == .enabled else { badgePermissionDenied = true; return }
            failedNoticeSetting = !inbox.setHomeUnreadBadge(true)
        }
    }

    private func requestMessageNotificationPermissions() {
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) }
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
            accountTab(title: "消息", symbol: "bubble.left.and.bubble.right") { inbox, workspace in
                ConversationInbox(store: inbox, workspace: workspace)
            }
            .tabItem { Label("消息", systemImage: "bubble.left.and.bubble.right") }
            .badge(accountEntry == .offlineDemo ? store.unreadCount : liveInbox?.unreadCount ?? 0)
            .tag(WorkspaceTab.messages)

            accountTab(title: "通讯录", symbol: "person.2") { inbox, workspace in
                ContactsDirectory(store: inbox, workspace: workspace)
            }
            .tabItem { Label("通讯录", systemImage: "person.2") }
            .tag(WorkspaceTab.contacts)

            NavigationStack {
                Form {
                    Section("偏好设置") {
                        NavigationLink {
                            AppAppearancePanel(selection: $appearance)
                        } label: {
                            LabeledContent { Text(appearance.title) } label: {
                                Label("外观", systemImage: "circle.lefthalf.filled")
                            }
                        }
                        if native != nil {
                            NavigationLink {
                                LocalChatLinkEntry { link in
                                    if scenePhase == .active { incomingChatLink = link }
                                }
                            } label: {
                                Label("粘贴本机链接", systemImage: "link")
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
                            NavigationLink {
                                LocalAutomationSettings(workspace: native)
                            } label: {
                                Label("快捷指令", systemImage: "square.stack")
                            }
                            if native.isPhoneDirectSetup {
                                NavigationLink {
                                    DirectPhoneAccountsPanel(workspace: native, accounts: directAccounts,
                                                             add: configureDirect, select: { selectDirect($0, native) },
                                                             rename: { try renameDirect($0, $1, native) })
                                } label: {
                                    LabeledContent("直连账号", value: String(localized: "auth.accounts.count", defaultValue: "\(directAccounts.count) 个"))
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
                                Button { confirmDirectDeepSeek = true } label: {
                                    LabeledContent(String(localized: "DeepSeek 接入"), value: native.isDirectDeepSeekEnabled ? String(localized: "已启用") : String(localized: "未启用"))
                                }
                                .disabled(!native.canRemovePhoneSetup)
                                .confirmationDialog("管理 DeepSeek 接入", isPresented: $confirmDirectDeepSeek, titleVisibility: .visible) {
                                    Button(native.isDirectDeepSeekEnabled ? String(localized: "更新接收地址") : String(localized: "启用接入")) {
                                        changeDirectDeepSeek(true, native)
                                    }
                                    if native.isDirectDeepSeekEnabled {
                                        Button("暂停接入", role: .destructive) { changeDirectDeepSeek(false, native) }
                                    }
                                    Button("取消", role: .cancel) {}
                                } message: {
                                    Text(String(localized: "summary.deepseek.destination", defaultValue: "地址：\(DirectPhoneProfile.deepSeekEndpoint)\n只解析此域名，不发送聊天或密钥。摘要规则仍需单独授权；暂停接入不删除密钥。"))
                                }
                                NavigationLink {
                                    DirectWebhookSetupPanel(workspace: native) { url in
                                        try await changeDirectWebhook(url, native)
                                    }
                                } label: {
                                    LabeledContent("Webhook 接收地址", value: native.keywordWebhookURLs.isEmpty ? "未配置" : "已配置")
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
                            NavigationLink {
                                AccountPanel(connection: connection, inbox: store)
                            } label: {
                                LabeledContent("演示会话", value: connection.phase.title)
                            }
                            LabeledContent("已同步样本", value: "\(store.syncedMessageCount) 条")
                            LabeledContent("待适配的样本指令", value: "\(store.snapshot.deferred.count) 条")
                        }
                    }
                    if accountEntry == .offlineDemo {
                        Section("演示数据") {
                            Text("联系人和同步消息均为合成数据。置顶、已读和你输入的内容只保存在本机。")
                                .foregroundStyle(.secondary)
                            Button("清除我输入的演示消息", role: .destructive) { confirmReset = true }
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
                                    LocalRecallHistoryPanel(store: inbox, workspace: native)
                                        .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("本机撤回快照", systemImage: "archivebox")
                                }
                                NavigationLink {
                                    ChatMirrorOverviewPanel(store: inbox, workspace: native) { chat, key in
                                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                    }
                                    .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("多会话镜像对比", systemImage: "square.split.2x1")
                                }
                                NavigationLink {
                                    ChatMirrorExportPanel(chat: nil, store: inbox, workspace: native)
                                        .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("导出多会话镜像", systemImage: "doc.badge.arrow.up")
                                }
                            } else {
                                LabeledContent("本机存储", value: "连接后可用")
                            }
                        }
                    }
                    Section("任务") {
                        if let native {
                            if let inbox = liveInbox {
                                NavigationLink {
                                    LocalTaskCenter(store: inbox, workspace: native) { chat, key in
                                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                    }
                                    .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("本机任务", systemImage: "list.bullet.rectangle")
                                }
                                NavigationLink {
                                    LocalSyncActivity(store: inbox, workspace: native) { chat, key in
                                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                    }
                                    .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("同步记录", systemImage: "clock.arrow.circlepath")
                                }
                            } else {
                                LabeledContent("本机任务", value: "连接后可用")
                                LabeledContent("同步记录", value: "连接后可用")
                            }
                        } else {
                            NavigationLink {
                                LocalTaskCenter(store: store, workspace: nil) { chat, key in
                                    Conversation(chat: chat, store: store, initialSearchTarget: key)
                                }
                            } label: {
                                Label("本机任务（演示）", systemImage: "list.bullet.rectangle")
                            }
                        }
                    }
                    Section("归档") {
                        if let native {
                            if let inbox = liveInbox {
                                NavigationLink {
                                    LocalArchivePanel(store: inbox, workspace: native,
                                                      permitsSelection: { native.canSelectArchive(in: inbox) }, makeReader: {
                                        native.localArchive(in: inbox, threads: $0)
                                    }) { chat, key in
                                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                                    }
                                    .id(ObjectIdentifier(inbox))
                                } label: {
                                    Label("本机聊天归档", systemImage: "archivebox")
                                }
                            } else {
                                LabeledContent("本机聊天归档", value: "连接后可用")
                            }
                        } else {
                            NavigationLink {
                                LocalArchivePanel(store: store, makeReader: { selected in
                                    LocalArchiveReader(store: store, threads: selected) { true }
                                }) { chat, key in
                                    Conversation(chat: chat, store: store, initialSearchTarget: key)
                                }
                            } label: {
                                Label("本机聊天归档（演示）", systemImage: "archivebox")
                            }
                        }
                    }
                    if let inbox = liveInbox {
                        Section {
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
                            .disabled(!inbox.foregroundChatAlertsEnabled && !inbox.foregroundChatSoundEnabled)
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
                            Button("打开系统通知设置", systemImage: "bell.badge") {
                                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            Toggle("前台来电铃声", systemImage: "phone.arrow.down.left", isOn: Binding(get: {
                                inbox.foregroundCallSoundEnabled
                            }, set: { enabled in
                                guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                                      liveInbox === inbox else { return }
                                failedNoticeSetting = !inbox.setForegroundCallSound(enabled)
                            }))
                        } footer: {
                            Text("前台显示应用内横幅。若 iOS 还在运行且原连接仍可用，后台用系统通知和角标提示；挂起后不会持续收信。系统横幅、声音和角标可分别设置。")
                        }
                    }
                    if let native, let inbox = liveInbox {
                        Section("自动化") {
                            NavigationLink {
                                KeywordForwardingPanel(store: inbox, workspace: native)
                                    .id(ObjectIdentifier(inbox))
                            } label: {
                                Label("关键词转发", systemImage: "arrowshape.turn.up.right")
                            }
                            NavigationLink {
                                LocalMCPPanel(store: inbox, workspace: native, summaries: summaryBoard)
                                    .id(ObjectIdentifier(inbox))
                            } label: {
                                Label("MCP 接入", systemImage: "network")
                            }
                            if let board = summaryBoard, board.account == native.account {
                                NavigationLink {
                                    LocalSummaryPanel(board: board, store: inbox, workspace: native) {
                                        scenePhase == .active && liveInbox === inbox && summaryBoard === board
                                    }
                                    .id(ObjectIdentifier(board))
                                } label: {
                                    Label("定时聊天摘要", systemImage: "list.bullet.rectangle")
                                }
                            } else {
                                LabeledContent("定时聊天摘要", value: "本机记录不可用")
                            }
                        }
                    }
                    Section("设备") {
                        NavigationLink {
                            LocalPerformancePanel(firstInterfaceSeconds: firstInterfaceSeconds,
                                                  settingsVisible: selectedWorkspaceTab == .settings && videoLayout != .fullscreen,
                                                  workspace: native, store: liveInbox)
                        } label: {
                            Label("本机性能", systemImage: "gauge.with.dots.needle.33percent")
                        }
                        NavigationLink {
                            CallAudioPreviewPanel()
                        } label: {
                            Label("通话音频自检", systemImage: "waveform")
                        }
                    }
                }
                .navigationTitle("设置")
                .alert("未能保存提醒设置", isPresented: $failedNoticeSetting) {
                    Button("好", role: .cancel) {}
                }
                .alert("清除你输入的演示消息？", isPresented: $confirmReset) {
                    Button("清除", role: .destructive) { store.reset() }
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
                              let (inbox, chat, _) = native.foregroundChatNoticeTarget(notice) {
                        foregroundMessageBanner(native: native, notice: notice, name: inbox.currentTitle(chat),
                                                hideName: chat.id == inbox.currentTitle(chat))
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
                            ? (callConfirmation?.notice.video == true ? String(localized: "接听视频通话？") : String(localized: "接听这通语音邀请？"))
                            : String(localized: "拒接这通来电？"),
                            isPresented: $confirmCallAction, presenting: callConfirmation) { choice in
            Button(choice.answer ? String(localized: "确认接听") : String(localized: "确认拒接"), role: choice.answer ? nil : .destructive) {
                callConfirmation = nil
                if let native {
                    Task {
                        if choice.answer { native.answerIncomingVoice(choice.notice) }
                        else { await native.declineIncomingCall(choice.notice) }
                    }
                }
            }
            Button(String(localized: "取消"), role: .cancel) { callConfirmation = nil }
        } message: { choice in
            let name = native?.incomingCallName(choice.notice) ?? String(localized: "微信来电")
            Text(choice.answer
                 ? (choice.notice.video ? String(localized: "call.incoming.answer.video", defaultValue: "\(name)。本机镜头和麦克风默认关闭，可在通话中手动开启。")
                    : String(localized: "call.incoming.answer.audio", defaultValue: "\(name)。连接后麦克风默认静音，可手动开启。"))
                 : String(localized: "call.incoming.decline", defaultValue: "\(name)。确认会向微信提交拒接；隐藏提示不会提交。"))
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
            Button(String(localized: "取消"), role: .cancel) { conferenceConfirmation = nil }
        } message: { invite in
            if let native, let chat = native.conferenceChat(invite),
               let inbox = native.inbox {
                Text(String(localized: "call.group.join", defaultValue: "加入「\(inbox.currentTitle(chat))」的群通话。麦克风默认静音，不会开启摄像头。"))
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
            localChatRoute = nil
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
                                         name: String, hideName: Bool) -> some View {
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
                        Text(String(localized: "微信新消息")).font(.subheadline.weight(.semibold))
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
            .accessibilityHint(String(localized: "定位到原消息"))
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
            .accessibilityLabel(String(localized: "快速回复"))
            .accessibilityHint(String(localized: "打开回复框，不会立即发送"))
            Button { native.dismissForegroundChatNotice(notice.id) } label: {
                Image(systemName: "xmark").font(.caption).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "关闭消息提醒"))
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 14)
    }

    private func inlineVideoControls(_ id: String) -> some View {
        HStack(spacing: 2) {
            VideoLayoutButton(title: String(localized: "全屏"), systemImage: "arrow.up.left.and.arrow.down.right") {
                setVideoLayout(.fullscreen, for: id)
            }
            VideoLayoutButton(title: String(localized: "缩到应用内小窗"), systemImage: "rectangle.on.rectangle") {
                setVideoLayout(.floating, for: id)
            }
        }
        .padding(.leading, 20).padding(.top, 6)
    }

}

@MainActor
private struct CallAudioPreviewPanel: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var audio = CallDeviceAudio()
    @State private var playback: Task<Void, Never>?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Button {
                    if playback == nil { play() }
                    else { stop() }
                } label: {
                    Label(playback == nil ? String(localized: "播放测试音") : String(localized: "停止"), systemImage: playback == nil ? "play.circle" : "stop.circle")
                }
                .disabled(scenePhase != .active)
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("本机输出")
            } footer: {
                Text("播放两声合成音。不使用麦克风，不连接微信，也不会发起通话。静音模式下可能听不到。")
            }
        }
        .navigationTitle("通话音频自检")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { stop() }
        .onChange(of: scenePhase) { _, next in if next != .active { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                stop()
            }
        }
    }

    private func play() {
        guard scenePhase == .active, playback == nil else { return }
        do {
            try audio.startPreview()
            message = String(localized: "正在播放…")
            playback = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(1100)) } catch { return }
                audio.stop()
                playback = nil
                message = String(localized: "播放结束。没听到时，请检查静音模式和音量。")
            }
        } catch {
            message = String(localized: "无法启动音频输出，请检查当前音频设备。")
        }
    }

    private func stop() {
        playback?.cancel()
        playback = nil
        audio.stop()
        message = nil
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
                            Text(String(localized: "请在本机任务中核对发送状态。不会自动重发。"))
                        } else if result == .accepted {
                            Text(String(localized: "已获服务端确认，不代表对方已收到或已读。"))
                        }
                    }
                } else if sending != nil {
                    ProgressView(String(localized: "正在提交…"))
                } else if notSubmitted || target == nil {
                    ContentUnavailableView(String(localized: "回复未提交"), systemImage: "bubble.left",
                                           description: Text(String(localized: "原消息、会话或连接已变化，或回复已到期。")))
                } else if let target {
                    Section(target.group
                            ? String(localized: "chat.quickReply.group", defaultValue: "收件人 · 群聊")
                            : String(localized: "chat.quickReply.direct", defaultValue: "收件人 · 私聊")) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: target.title).font(.headline)
                            if target.title != target.id {
                                Text(verbatim: target.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section(String(localized: "回复内容")) {
                        TextField(String(localized: "输入回复"), text: $draft, axis: .vertical)
                            .lineLimit(3...8).focused($editing)
                    }
                    Section {
                        Button(String(localized: "发送"), action: send).fontWeight(.semibold)
                            .disabled(ForegroundReplyReview.body(draft) == nil ||
                                      workspace.summaryDeliveryScope(store: store) != scope)
                    } footer: {
                        Text(String(localized: "只发送文字，不引用原消息，也不改变未读状态。"))
                    }
                }
            }
            .privacySensitive()
            .navigationTitle(String(localized: "快速回复"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(sending == nil && (result != nil || notSubmitted || target == nil) ? String(localized: "关闭") : String(localized: "取消"), action: dismiss)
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
              workspace.summaryDeliveryScope(store: store) == scope else { return }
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

private struct IncomingCallBanner: View {
    let name: String
    let video: Bool
    let answer: (() -> Void)?
    let decline: (() -> Void)?
    let hide: () -> Void

    var body: some View {
        IncomingInvitationCard(symbol: video ? "video.fill" : "phone.fill",
                               hideLabel: "隐藏来电提示", hideHint: "不会拒接或结束微信通话",
                               hide: hide, hasActions: answer != nil || decline != nil) {
            Text(video ? String(localized: "视频通话邀请") : String(localized: "语音通话邀请"))
                .font(.subheadline.weight(.semibold))
            Text(verbatim: name).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            if answer == nil {
                Text("当前不能接听").font(.footnote).foregroundStyle(.secondary)
            }
        } actions: { expanded in
            if let decline {
                IncomingInvitationAction(title: "拒接", symbol: "phone.down",
                                         hint: "先核对来电，不会立即拒接", emphasis: .destructive,
                                         expanded: expanded, action: decline)
            }
            if let answer {
                IncomingInvitationAction(title: "接听", symbol: video ? "video" : "phone",
                                         hint: "先核对邀请，不会立即接听", emphasis: .primary,
                                         expanded: expanded, action: answer)
            }
        }
    }
}

private struct IncomingConferenceBanner: View {
    let group: String?
    let caller: String?
    let join: (() -> Void)?
    let openGroup: (() -> Void)?
    let hide: () -> Void

    var body: some View {
        IncomingInvitationCard(symbol: "person.2.wave.2.fill",
                               hideLabel: "隐藏群通话邀请", hideHint: "不会拒绝邀请或结束群通话",
                               hide: hide, hasActions: openGroup != nil || join != nil) {
            Text("群通话邀请").font(.subheadline.weight(.semibold))
            if let group { Text(verbatim: group).font(.footnote.weight(.semibold)).lineLimit(2) }
            Text(caller.map {
                String(localized: "call.incoming.invited", defaultValue: "\($0) 发起邀请")
            } ?? String(localized: "收到群成员的邀请"))
                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
        } actions: { expanded in
            if let openGroup {
                IncomingInvitationAction(title: "查看群聊", symbol: "bubble.left",
                                         hint: "打开群聊，不会加入通话", emphasis: .secondary,
                                         expanded: expanded, action: openGroup)
            }
            if let join {
                IncomingInvitationAction(title: "加入通话", symbol: "phone",
                                         hint: "确认后加入，麦克风默认静音", emphasis: .primary,
                                         expanded: expanded, action: join)
            }
        }
    }
}

private struct IncomingInvitationCard<Details: View, Actions: View>: View {
    let symbol: String
    let hideLabel: LocalizedStringKey
    let hideHint: LocalizedStringKey
    let hide: () -> Void
    let hasActions: Bool
    @ViewBuilder let details: () -> Details
    @ViewBuilder let actions: (Bool) -> Actions
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: symbol)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.teal)
                        .padding(9)
                        .background(.teal.opacity(0.12), in: Circle())
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3, content: details)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                Button(action: hide) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hideLabel)
                .accessibilityHint(hideHint)
            }

            if hasActions {
                if typeSize.isAccessibilitySize {
                    stackedActions
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { actions(false) }
                            .fixedSize(horizontal: true, vertical: false)
                        stackedActions
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(.secondary.opacity(0.15))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    private var stackedActions: some View {
        VStack(alignment: .leading, spacing: 6) { actions(true) }
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct IncomingInvitationAction: View {
    enum Emphasis: Equatable { case primary, secondary, destructive }

    let title: LocalizedStringKey
    let symbol: String
    let hint: LocalizedStringKey
    let emphasis: Emphasis
    let expanded: Bool
    let action: () -> Void

    private var tint: Color {
        switch emphasis {
        case .primary: AppPalette.accent
        case .secondary: .secondary
        case .destructive: .red
        }
    }

    var body: some View {
        Button(role: emphasis == .destructive ? .destructive : nil, action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minWidth: 44, maxWidth: expanded ? .infinity : nil, minHeight: 44,
                       alignment: expanded ? .leading : .center)
                .foregroundStyle(emphasis == .secondary ? Color.primary : tint)
                .background(tint.opacity(emphasis == .primary ? 0.16 : 0.09), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(hint)
    }
}

private struct LiveVoiceBar: View {
    let call: VoiceCallDisplay
    let mute: () -> Void
    let end: () -> Void
    let playback: () -> Void
    let roster: (() -> Void)?
    let invite: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: call.conference ? "person.2.circle.fill" : call.video ? "video.circle.fill" : "phone.circle.fill")
                    .font(.title2).foregroundStyle(.teal).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(call.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(call.statusTitle)
                        .font(.caption).foregroundStyle(.secondary)
                    if let summary = call.invitationSummary, summary.rejected > 0 || summary.unknown > 0 || summary.verificationRequired {
                        Text(summary.text).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let roster {
                    Menu {
                        Button(action: roster) { Label("通话成员", systemImage: "person.2") }
                        if let invite {
                            Button(action: invite) { Label("邀请群成员", systemImage: "person.badge.plus") }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("通话选项")
                }
                if call.pendingInvite != nil {
                    ProgressView().accessibilityLabel("正在核对邀请结果")
                }
                if call.phase == .ready {
                    Button(action: playback) {
                        Image(systemName: call.playbackSymbol).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(call.playbackAction)
                    Button(action: mute) {
                        Image(systemName: call.muted ? "mic.slash.fill" : "mic.fill")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(call.muted ? String(localized: "打开麦克风") : String(localized: "静音麦克风"))
                }
                Button(role: .destructive, action: end) {
                    Image(systemName: "phone.down.fill")
                        .frame(width: 44, height: 44)
                }
                .disabled(call.phase == .ending)
                .accessibilityLabel(call.outgoing && (call.phase == .connecting || call.phase == .ringing) ? String(localized: "取消呼叫") :
                    call.conference ? String(localized: "离开群通话") : String(localized: "结束通话"))
            }
        }
        .buttonStyle(.borderless)
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

private extension VoiceCallDisplay {
    var playbackAction: String { playbackMuted ? String(localized: "恢复通话播放") : String(localized: "静音通话播放") }
    var playbackSymbol: String { playbackMuted ? "speaker.slash.fill" : "speaker.wave.2.fill" }
}

@MainActor
private struct CallRosterPanel: View {
    let native: NativeWorkspace
    let id: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let call = native.voiceDisplay, call.id == id, call.phase == .ready || call.phase == .ringing {
                    members(call)
                } else {
                    ContentUnavailableView("通话已结束", systemImage: "phone.down")
                }
            }
            .navigationTitle("通话成员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func members(_ call: VoiceCallDisplay) -> some View {
        let group = call.roster?.groupMembers ?? []
        let joined = group.filter { $0.membership == .joined }
        let invited = group.filter { $0.membership == .invited }
        return List {
            Section {
                row(String(localized: "我"), state: call.phase == .ready ? (call.muted ? String(localized: "麦克风静音") : String(localized: "麦克风开启")) : String(localized: "连接中"),
                    camera: call.video ? native.callCameraStatus == .on : nil, local: true)
            }
            if call.conference {
                Section(String(localized: "call.roster.joined", defaultValue: "已加入 · \(joined.count)")) {
                    if joined.isEmpty { Text("暂无其他成员加入").foregroundStyle(.secondary) }
                    ForEach(joined) { member in
                        row(native.callMemberName(member, for: call), state: micLabel(member.microphoneEnabled),
                            camera: call.video ? member.cameraEnabled : nil)
                    }
                }
                if !invited.isEmpty {
                    Section(String(localized: "call.roster.invited", defaultValue: "受邀 · \(invited.count)")) {
                        ForEach(invited) { member in
                            row(native.callMemberName(member, for: call), state: "尚未加入", camera: nil)
                        }
                    }
                }
            } else {
                Section {
                    row(call.name,
                        state: call.phase == .ready ? micLabel(call.roster?.peerMicrophoneMuted.map { !$0 }) : call.statusTitle,
                        camera: call.video ? call.roster?.peerCameraEnabled : nil)
                }
            }
            if call.video && call.phase == .ready {
                CallVideoDiagnosticSection(native: native, id: call.id)
            }
        }
        .listStyle(.insetGrouped)
    }

    private func micLabel(_ enabled: Bool?) -> String {
        guard let enabled else { return String(localized: "已加入 · 麦克风状态未确认") }
        return enabled ? String(localized: "麦克风开启") : String(localized: "麦克风静音")
    }

    private func row(_ name: String, state: String, camera: Bool?, local: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: local ? "person.crop.circle.fill" : "person.crop.circle")
                .font(.title2).foregroundStyle(.teal).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.subheadline.weight(.semibold))
                Text(state).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let camera {
                Image(systemName: camera ? "video.fill" : "video.slash")
                    .foregroundStyle(camera ? Color.teal : Color.secondary)
                    .accessibilityLabel(camera ? String(localized: "摄像头开启") : String(localized: "摄像头关闭"))
            }
        }
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct CallVideoDiagnosticSection: View {
    let native: NativeWorkspace
    let id: String
    @Environment(\.scenePhase) private var scene
    @State private var expanded = false
    @State private var copied = false
    @State private var snapshot: CallVideoDiagnostic?

    private var observing: Bool { expanded && scene == .active }

    private func cameraLabel(_ status: CallCameraStatus) -> String {
        switch status {
        case .unavailable: String(localized: "本机镜头不可用")
        case .off: String(localized: "镜头未开启")
        case .waiting: String(localized: "正在开启本机镜头")
        case .on: String(localized: "摄像头开启")
        case .failed: String(localized: "本机镜头启动失败")
        }
    }

    var body: some View {
        Section {
            DisclosureGroup("视频诊断", isExpanded: $expanded) {
                if observing, let snapshot {
                    LabeledContent("本机镜头", value: cameraLabel(snapshot.camera))
                    if let outbound = snapshot.uplink {
                        LabeledContent("采集帧", value: outbound.captured.formatted())
                        LabeledContent("已编码帧", value: outbound.encoded.formatted())
                        LabeledContent("已进入上行队列的帧", value: outbound.queued.formatted())
                        LabeledContent("本机已发送的 UDP 包", value: outbound.packets.formatted())
                    } else {
                        Text("暂无本机视频上行数据").foregroundStyle(.secondary)
                    }
                    if let inbound = snapshot.downlink {
                        if snapshot.downlinkIsSelectedGroupStream {
                            Text("下行仅统计当前选中的视频").foregroundStyle(.secondary)
                        }
                        LabeledContent("已提交渲染的帧", value: inbound.submitted.formatted())
                        LabeledContent("未能提交渲染的帧", value: inbound.rejected.formatted())
                    } else {
                        Text("暂无视频下行数据").foregroundStyle(.secondary)
                    }
                    Button {
                        guard observing, let current = native.videoDiagnostic(for: id) else { return }
                        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: current.report(build: build)]],
                                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                        copied = true
                    } label: {
                        Label(copied ? String(localized: "已复制日志") : String(localized: "复制视频诊断"),
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    Text("本机发送或提交渲染，不代表对端已收到或画面已显示。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: observing) {
            copied = false
            guard observing else { snapshot = nil; return }
            while !Task.isCancelled {
                let current = native.videoDiagnostic(for: id)
                if snapshot != current { snapshot = current }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}

@MainActor
private struct VideoLayoutButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.64), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

@MainActor
private struct CallVideoViewport: View {
    let native: NativeWorkspace
    let call: VoiceCallDisplay
    var compact = false
    var pictureInPictureSource: CallPiPSource? = nil

    private var memberName: String? {
        native.conferenceVideoChoices.first(where: { $0.id == native.conferenceVideoFocus })?.name
    }

    private var status: String {
        guard call.conference else { return String(localized: "等待对方视频…") }
        if native.conferenceVideoUnavailable { return compact ? String(localized: "视频不可用") : String(localized: "部分视频不可用，仍可语音通话") }
        return native.conferenceVideoChoices.isEmpty ? String(localized: "暂无成员开启摄像头") : String(localized: "正在接收视频…")
    }

    var body: some View {
        ZStack {
            Color.black
            VideoOutputSurface(frameLayer: native.callVideoReceiver?.layer, rotated: native.callVideoRotated,
                               pictureInPictureSource: pictureInPictureSource)
                .accessibilityLabel(memberName.map { String(localized: "call.video.member", defaultValue: "\($0) 的视频") } ?? (call.conference ? String(localized: "群通话视频") : String(localized: "对方的视频")))
            if !native.callHasPicture {
                Label(status, systemImage: "video")
                    .font(compact ? .caption2 : .footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(.horizontal, 8)
            }
        }
    }
}

@MainActor
private struct FloatingVideoCall: View {
    let native: NativeWorkspace
    let call: VoiceCallDisplay
    let anchor: VideoCallPresentation.Anchor
    let move: (VideoCallPresentation.Anchor) -> Void
    let expand: () -> Void
    let dock: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag = CGSize.zero
    private enum DragSpace { static let name = "floating-video-drag" }

    var body: some View {
        GeometryReader { proxy in
            let placement = FloatingCallLayout(viewport: proxy.size)
            if placement.size.height >= 44, placement.size.width >= 132 {
                card(placement)
                    .frame(width: placement.size.width, height: placement.size.height)
                    .position(placement.center(for: anchor, drag: drag))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: anchor)
            }
        }
        .coordinateSpace(name: DragSpace.name)
    }

    private func card(_ placement: FloatingCallLayout) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                grip(placement)
                if !placement.showsVideo {
                    control(String(localized: "全屏观看"), symbol: "arrow.up.left.and.arrow.down.right", action: expand)
                    control(String(localized: "还原顶部视频"), symbol: "arrow.up.to.line", action: dock)
                }
            }
            .frame(height: 44)
            if placement.showsVideo {
                Button(action: expand) {
                    CallVideoViewport(native: native, call: call, compact: true)
                        .frame(width: placement.size.width, height: placement.size.height - 88)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "call.video.full", defaultValue: "全屏观看\(call.name)的视频"))
                HStack {
                    control(call.muted ? String(localized: "打开麦克风") : String(localized: "静音麦克风"),
                            symbol: call.muted ? "mic.slash.fill" : "mic.fill") {
                        if ownsReadyCall { native.toggleVoiceMute() }
                    }
                    Spacer(minLength: 0)
                    control(String(localized: "还原顶部视频"), symbol: "arrow.up.to.line", action: dock)
                    Spacer(minLength: 0)
                    control(call.conference ? String(localized: "离开群通话") : String(localized: "结束通话"), symbol: "phone.down.fill", tint: .red) {
                        if ownsReadyCall { native.endIncomingVoice() }
                    }
                }
                .frame(height: 44)
            }
        }
        .foregroundStyle(.white)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15).strokeBorder(.white.opacity(0.18))
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.36), radius: 12, y: 5)
    }

    private var ownsReadyCall: Bool {
        native.voiceDisplay?.id == call.id && native.voiceDisplay?.phase == .ready
    }

    private func grip(_ placement: FloatingCallLayout) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal").font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.65))
            Text(call.name).lineLimit(1).font(.caption.weight(.semibold))
            if native.callCameraStatus == .on {
                Image(systemName: "video.fill").font(.caption2).foregroundStyle(.teal)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 7, coordinateSpace: .named(DragSpace.name))
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                let location = placement.center(for: anchor, drag: value.translation)
                move(placement.snapped(location, from: anchor))
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(native.callCameraStatus == .on
                            ? String(localized: "call.video.move.camera", defaultValue: "移动视频小窗，\(call.name)，本机镜头已开启")
                            : String(localized: "call.video.move", defaultValue: "移动视频小窗，\(call.name)"))
        .accessibilityAction(named: Text("移到左侧")) { move(.init(side: .leading, vertical: anchor.vertical)) }
        .accessibilityAction(named: Text("移到右侧")) { move(.init(side: .trailing, vertical: anchor.vertical)) }
        .accessibilityAction(named: Text("移到顶部")) { move(.init(side: anchor.side, vertical: 0)) }
        .accessibilityAction(named: Text("移到底部")) { move(.init(side: anchor.side, vertical: 1)) }
    }

    private func control(_ label: String, symbol: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

@MainActor
private struct FullscreenVideoCall: View {
    let native: NativeWorkspace
    let call: VoiceCallDisplay
    let minimize: () -> Void
    let dock: () -> Void
    let roster: () -> Void
    let invite: (() -> Void)?
    @State private var pictureInPictureSource = CallPiPSource()

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                VideoLayoutButton(title: String(localized: "返回聊天并保留小窗"), systemImage: "chevron.left", action: minimize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(call.name).font(.headline).lineLimit(1)
                    Text(call.conference ? String(localized: "群视频通话") : String(localized: "视频通话"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                VideoLayoutButton(title: String(localized: "通话成员"), systemImage: "person.2", action: roster)
                if AVPictureInPictureController.isPictureInPictureSupported() {
                    VideoLayoutButton(title: String(localized: "系统画中画"), systemImage: "pip.enter") {
                        native.startSystemPictureInPicture(for: call.id, source: pictureInPictureSource.view)
                    }
                    .disabled(!native.canStartSystemPictureInPicture(for: call.id))
                    .accessibilityHint("对方画面出现后可在其他 App 上方继续通话")
                }
                VideoLayoutButton(title: String(localized: "退出全屏，恢复顶部视频"), systemImage: "arrow.down.right.and.arrow.up.left", action: dock)
            }
            .padding(.horizontal, 12)
            CallVideoViewport(native: native, call: call, pictureInPictureSource: pictureInPictureSource)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if let preview = native.callCameraPreview, native.callCameraStatus == .on {
                        CameraPreviewSurface(preview: preview)
                            .frame(width: 88, height: 115)
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.6)) }
                            .padding(12)
                            .accessibilityLabel("本机镜头预览")
                    }
                }
            if call.conference {
                ConferenceVideoTabs(choices: native.conferenceVideoChoices, selected: native.conferenceVideoFocus,
                                    select: native.focusConferenceVideo)
                    .padding(.horizontal, 14)
            }
            callControls
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .top) {
            if let status = native.callActionNotice { CallResultToast(text: status) }
        }
        .accessibilityAction(.escape, minimize)
    }

    private var callControls: some View {
        HStack(spacing: 14) {
            control(call.playbackAction, symbol: call.playbackSymbol) { native.toggleCallPlayback(for: call.id) }
            control(call.muted ? String(localized: "打开麦克风") : String(localized: "静音麦克风"),
                    symbol: call.muted ? "mic.slash.fill" : "mic.fill") {
                if native.voiceDisplay?.id == call.id { native.toggleVoiceMute() }
            }
            control(native.callCameraStatus.title, symbol: native.callCameraStatus == .on ? "video.fill" : "video.slash") {
                if native.voiceDisplay?.id == call.id { native.toggleCallCamera() }
            }
            .disabled(native.callCameraStatus == .unavailable)
            if let invite { control(String(localized: "邀请群成员"), symbol: "person.badge.plus", action: invite) }
            control(call.conference ? String(localized: "离开群通话") : String(localized: "结束通话"), symbol: "phone.down.fill", destructive: true) {
                if native.voiceDisplay?.id == call.id { native.endIncomingVoice() }
            }
        }
        .padding(.vertical, 6)
    }

    private func control(_ label: String, symbol: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 52, height: 52)
                .background(destructive ? Color.red : Color(white: 0.19), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

@MainActor
private final class CallPiPSource {
    weak var view: UIView?
}

@MainActor
private struct ConferenceVideoTabs: View {
    let choices: [ConferenceVideoChoice]
    let selected: UInt32?
    let select: (UInt32) -> Void

    var body: some View {
        if !choices.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(choices) { choice in
                        Button { select(choice.id) } label: {
                            Label(choice.name, systemImage: choice.id == selected ? "video.fill" : "video")
                                .lineLimit(1).font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12).frame(minHeight: 44)
                                .background(choice.id == selected ? Color.teal.opacity(0.24) : Color.secondary.opacity(0.13),
                                            in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(choice.id == selected ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }
}

@MainActor
private struct ConferenceVideoStage: View {
    let receiver: CallVideoReceiver?
    let playing: Bool
    let rotated: Bool
    let choices: [ConferenceVideoChoice]
    let selected: UInt32?
    let unavailable: Bool
    let select: (UInt32) -> Void
    let camera: CallCameraStatus
    let preview: AVCaptureVideoPreviewLayer?
    let toggleCamera: () -> Void

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                Color.black
                if let receiver {
                    VideoOutputSurface(frameLayer: receiver.layer, rotated: rotated)
                        .id(ObjectIdentifier(receiver))
                        .accessibilityLabel(choices.first(where: { $0.id == selected }).map { String(localized: "call.video.member", defaultValue: "\($0.name) 的视频") } ?? String(localized: "群通话视频"))
                }
                if !playing {
                    Label(unavailable ? String(localized: "部分视频不可用，仍可语音通话") :
                        choices.isEmpty ? String(localized: "暂无成员开启摄像头") : String(localized: "正在接收视频…"), systemImage: "video")
                        .multilineTextAlignment(.center)
                        .font(.footnote).foregroundStyle(.white)
                        .padding(.horizontal, 12)
                }
            }
            .frame(height: 162)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .modifier(CallCameraOverlay(camera: camera, preview: preview, toggle: toggleCamera))
            ConferenceVideoTabs(choices: choices, selected: selected, select: select)
        }
        .padding(.horizontal, 14)
    }
}

@MainActor
private struct LiveVideoStage: View {
    let receiver: CallVideoReceiver?
    let playing: Bool
    let rotated: Bool
    let camera: CallCameraStatus
    let preview: AVCaptureVideoPreviewLayer?
    let toggleCamera: () -> Void

    var body: some View {
        ZStack {
            Color.black
            if let receiver {
                VideoOutputSurface(frameLayer: receiver.layer, rotated: rotated)
                    .id(ObjectIdentifier(receiver))
                    .accessibilityLabel("对方的视频")
            }
            if !playing {
                Label("等待对方视频…", systemImage: "video")
                    .font(.footnote).foregroundStyle(.white)
            }
        }
        .frame(height: 166)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .modifier(CallCameraOverlay(camera: camera, preview: preview, toggle: toggleCamera))
        .padding(.horizontal, 14)
    }
}

@MainActor
private struct CallCameraOverlay: ViewModifier {
    let camera: CallCameraStatus
    let preview: AVCaptureVideoPreviewLayer?
    let toggle: () -> Void

    func body(content: Content) -> some View {
        content
        .overlay(alignment: .topTrailing) {
            if let preview, camera == .on {
                CameraPreviewSurface(preview: preview)
                    .frame(width: 62, height: 81)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.7)) }
                    .padding(8)
                    .accessibilityLabel("本机镜头预览")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Button(action: toggle) {
                Label(camera.title, systemImage: camera == .on ? "video.fill" : "video.slash")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 10).frame(minHeight: 44)
                    .background(.black.opacity(0.76), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint(camera == .on || camera == .waiting ? String(localized: "关闭本机镜头") : String(localized: "开启本机镜头"))
            .disabled(camera == .unavailable)
                .foregroundStyle(.white)
                .padding(8)
        }
    }

}

private extension CallCameraStatus {
    var title: String {
        switch self {
        case .unavailable: String(localized: "本机镜头不可用")
        case .off: String(localized: "开启本机镜头")
        case .waiting: String(localized: "正在开启 · 可取消")
        case .on: String(localized: "关闭本机镜头")
        case .failed: String(localized: "镜头未开启")
        }
    }
}

private struct CallResultToast: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
            .foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
            .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 20).padding(.top, 8)
            .allowsHitTesting(false)
    }
}

private struct CameraPreviewSurface: UIViewRepresentable {
    let preview: AVCaptureVideoPreviewLayer

    final class Surface: UIView {
        weak var preview: AVCaptureVideoPreviewLayer?

        func mount(_ next: AVCaptureVideoPreviewLayer) {
            guard preview !== next else { return }
            unmount()
            preview = next
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.addSublayer(next)
            next.frame = bounds
            CATransaction.commit()
        }

        func unmount() {
            if let preview, preview.superlayer === layer { preview.removeFromSuperlayer() }
            preview = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let preview, preview.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            preview.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.mount(preview)
        return view
    }
    func updateUIView(_ view: Surface, context: Context) { view.mount(preview) }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.unmount() }
}

private struct VideoOutputSurface: UIViewRepresentable {
    let frameLayer: AVSampleBufferDisplayLayer?
    let rotated: Bool
    var pictureInPictureSource: CallPiPSource? = nil

    final class Host: UIView {
        private(set) var frameLayer: AVSampleBufferDisplayLayer?
        var rotated = false

        init(_ frameLayer: AVSampleBufferDisplayLayer?) {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            clipsToBounds = true
            show(frameLayer)
        }
        required init?(coder: NSCoder) { nil }

        func show(_ frameLayer: AVSampleBufferDisplayLayer?) {
            if self.frameLayer !== frameLayer {
                if self.frameLayer?.superlayer === layer { self.frameLayer?.removeFromSuperlayer() }
                self.frameLayer = frameLayer
            }
            if let frameLayer, frameLayer.superlayer !== layer {
                layer.addSublayer(frameLayer)
                setNeedsLayout()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let frameLayer, frameLayer.superlayer === layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            frameLayer.bounds = .init(origin: .zero,
                size: rotated ? .init(width: bounds.height, height: bounds.width) : bounds.size)
            frameLayer.position = .init(x: bounds.midX, y: bounds.midY)
            frameLayer.setAffineTransform(rotated ? .init(rotationAngle: .pi / 2) : .identity)
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host(frameLayer)
        pictureInPictureSource?.view = view
        return view
    }
    func updateUIView(_ view: Host, context: Context) {
        if view.frameLayer !== frameLayer { view.show(frameLayer) }
        if view.rotated != rotated { view.rotated = rotated; view.setNeedsLayout() }
    }
    static func dismantleUIView(_ view: Host, coordinator: ()) {
        // A different surface may already have claimed the same renderer.
        if let frameLayer = view.frameLayer, frameLayer.superlayer === view.layer {
            frameLayer.removeFromSuperlayer()
        }
    }
}

@MainActor
private struct VoiceDialButton: View {
    let workspace: NativeWorkspace
    let store: DemoStore
    let chat: Chat
    var iconOnly = false
    @State private var selection: VoiceDialSelection?
    @State private var confirming = false

    var body: some View {
        if let target = workspace.voiceDialSelection(for: chat, in: store) {
            Button {
                selection = target
                confirming = true
            } label: {
                if iconOnly {
                    Image(systemName: "phone").frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("发起通话")
                } else {
                    Label("发起通话", systemImage: "phone")
                }
            }
            .confirmationDialog("发起通话？", isPresented: $confirming,
                                titleVisibility: .visible, presenting: selection) { confirmed in
                Button("语音通话") {
                    selection = nil
                    workspace.dialVoice(confirmed, for: chat, in: store)
                }
                Button("视频通话") {
                    selection = nil
                    workspace.dialVoice(confirmed, for: chat, in: store, video: true)
                }
                Button(String(localized: "取消"), role: .cancel) { selection = nil }
            } message: { confirmed in
                Text(String(localized: "call.dial.confirm", defaultValue: "呼叫\(confirmed.name)（\(confirmed.peer)）。麦克风和本机镜头默认关闭。"))
            }
        }
    }
}

@MainActor
private struct GroupVoiceDialButton: View {
    let workspace: NativeWorkspace
    let store: DemoStore
    let chat: Chat
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Image(systemName: "phone").frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("发起群通话")
        }
        .sheet(isPresented: $showing) {
            GroupVoicePicker(workspace: workspace, store: store, chat: chat)
        }
    }
}

@MainActor
private struct GroupVoicePicker: View {
    let workspace: NativeWorkspace
    let store: DemoStore
    let chat: Chat
    var callID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var refreshed = false
    @State private var query = ""
    @State private var selected: Set<String> = []
    @State private var confirming = false
    @State private var confirmedSelection: GroupVoiceSelection?

    private var members: [GroupMember] {
        guard refreshed else { return [] }
        return store.matchingGroupMembers(workspace.groupVoiceCandidates(for: chat, in: store, callID: callID), query: query).sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(store.currentTitle(chat), systemImage: "person.2.fill")
                        .font(.headline)
                        .foregroundStyle(.teal)
                    Text(callID == nil ? String(localized: "只有选中的群成员会收到邀请。加入时默认静音。")
                         : String(localized: "只邀请所选成员，不会新建群通话。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    if loading {
                        ProgressView("正在核对群成员…")
                    } else if !refreshed {
                        Button("重新加载群成员") { Task { await refresh() } }
                    } else if members.isEmpty {
                        Text(query.isEmpty ? String(localized: "没有可邀请的群成员") : String(localized: "没有匹配的群成员"))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(members) { member in
                        let checked = selected.contains(member.id)
                        Button {
                            if checked { selected.remove(member.id) }
                            else if selected.count < GroupVoiceSelection.limit { selected.insert(member.id) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.displayName).foregroundStyle(.primary)
                                    let details = store.memberSearchDetails(member)
                                    if !details.isEmpty {
                                        Text(verbatim: details.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    if member.displayName != member.id {
                                        Text(member.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? Color.teal : Color.secondary)
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(checked ? .isSelected : [])
                        .disabled(!checked && selected.count >= GroupVoiceSelection.limit)
                    }
                } header: {
                    Text(String(localized: "call.group.select", defaultValue: "选择群成员 · 已选 \(selected.count) 人"))
                }
            }
            .searchable(text: $query, prompt: "搜索群成员")
            .navigationTitle(callID == nil ? String(localized: "发起群通话") : String(localized: "邀请群成员"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    if let selection = workspace.groupVoiceSelection(selected, for: chat, in: store, callID: callID) {
                        confirmedSelection = selection
                        confirming = true
                    }
                } label: {
                    Label(selected.isEmpty ? String(localized: "选择后继续") : String(localized: "call.group.continue", defaultValue: "继续 · \(selected.count) 人"), systemImage: "phone.fill")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!refreshed || selected.isEmpty || !workspace.canPickGroupVoice(chat, in: store, callID: callID))
                .padding(.horizontal, 20).padding(.vertical, 8)
                .background(.bar)
            }
            .alert("向选中的群成员发出邀请？", isPresented: $confirming, presenting: confirmedSelection) { target in
                Button(callID == nil ? String(localized: "发起语音") : String(localized: "call.group.invite", defaultValue: "确认邀请 \(target.members.count) 人")) {
                    guard workspace.groupVoiceSelection(selected, for: chat, in: store, callID: callID) == target else {
                        confirmedSelection = nil
                        Task { await refresh() }
                        return
                    }
                    if callID != nil {
                        Task { await workspace.inviteGroupVoiceMembers(target, for: chat, in: store) }
                    } else {
                        workspace.startGroupVoice(target, for: chat, in: store)
                    }
                    dismiss()
                }
                if callID == nil {
                    Button("发起视频（本机摄像头关闭）") {
                        guard workspace.groupVoiceSelection(selected, for: chat, in: store) == target else {
                            confirmedSelection = nil
                            Task { await refresh() }
                            return
                        }
                        workspace.startGroupVoice(target, for: chat, in: store, video: true)
                        dismiss()
                    }
                }
                Button(String(localized: "返回选择"), role: .cancel) { confirmedSelection = nil }
            } message: { target in
                let names = ListFormatter.localizedString(byJoining: target.members.prefix(4).map(\.displayName))
                Text(target.members.count > 4
                     ? String(localized: "call.group.review.total", defaultValue: "\(target.name) · \(names) 等 \(target.members.count) 人")
                     : String(localized: "call.group.review", defaultValue: "\(target.name) · \(names)"))
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        loading = true
        refreshed = false
        let loaded = await workspace.refreshRoster(chat.id)
        guard !Task.isCancelled else { return }
        refreshed = loaded
        selected.formIntersection(workspace.groupVoiceCandidates(for: chat, in: store, callID: callID).map(\.id))
        loading = false
    }
}

@MainActor
private struct PhoneConnectionGate: View {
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
                        Text("微信已连接，但这台 iPhone 上的收件箱暂不可用。重试不会删除记录。")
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
private struct AuthorizedSessionPanel: View {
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
                                Text(String(localized: "auth.qr.renewal.count", defaultValue: "\(count) 次")).tag(count)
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
                        Button(workspace.savedOnDevice ? String(localized: "改用扫码授权") : String(localized: "请求授权扫码")) {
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
                     ? String(localized: "自动恢复受支持的微信连接。仅在没有可用授权时，需要另一台已登录同一账号的设备扫码。")
                     : String(localized: "只连接构建时预先批准的服务，不会自动重连。"))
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

            LocalMCPLoginControls(workspace: workspace)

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
                             ? String(localized: "通话前请授权麦克风。发起或接听后，小而美会自动选择本次通话可用的公网中继地址。")
                             : String(localized: "请在通话前完成授权。通话仅在前台可用，接通后默认静音和关闭镜头。权限也可在系统设置中修改。"))
                    }
                }
                Section {
                    NavigationLink {
                        ContactsDirectory(store: inbox, workspace: workspace)
                    } label: {
                        Label("账户通讯录", systemImage: "person.crop.square")
                    }
                    NavigationLink {
                        MediaDownloadSettings(workspace: workspace)
                    } label: {
                        Label("媒体下载", systemImage: "internaldrive")
                    }
                }
                Section("账户收件箱") {
                    NavigationLink {
                        ConversationInbox(store: inbox, workspace: workspace)
                            .id(ObjectIdentifier(inbox))
                    } label: { Label("打开账户收件箱", systemImage: "tray") }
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
            Text(String(localized: "auth.logout.detail", defaultValue: "账户：\(workspace.account)\n将停止本机会话、清理本机恢复凭据，并提交一次退出请求。保留聊天记录；不会确认其他设备的登录状态。"))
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
                else { dismiss() } // Return to the existing Shortcut draft, not another send.
            case .inboxUnavailable:
                pairingFailure = .init(message: String(localized: "微信已连接，但本机收件箱暂不可用。请重试同步。"))
            case .interrupted:
                if workspace.phase == .approved { return }
                if case .failed = workspace.phase { return }
                pairingFailure = .init(message: String(localized: "打开账户时连接中断。请查看连接状态或重新扫码。"))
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
                    LabeledContent(title, value: String(localized: "auth.qr.seconds", defaultValue: "\(seconds) 秒"))
                        .monospacedDigit()
                } else if stillChecking {
                    ProgressView(workspace.pairingUsesSavedDevice ? String(localized: "正在核对确认状态…") : String(localized: "正在核对最后一次扫码状态…"))
                }
                if window.stage == .waiting && window.generation > 0 {
                    Label("二维码已换新，请扫描当前二维码", systemImage: "arrow.clockwise")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if window.stage == .waiting && window.renewalsRemaining > 0 {
                    Text(String(localized: "auth.qr.renewal.remaining", defaultValue: "未扫码到期后还可换码 \(window.renewalsRemaining) 次"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if window.stage != .approved {
                    if window.transientFailures > 0 {
                        Text(workspace.pairingUsesSavedDevice ? String(localized: "暂时无法检查确认；网络恢复后会继续核对。") : String(localized: "暂时无法检查扫码；网络错误不会触发换码。"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await workspace.checkApproval() }
                    } label: {
                        Label(stillChecking ? String(localized: "正在检查") : String(localized: "立即检查"), systemImage: "arrow.clockwise")
                    }
                    .disabled(scenePhase != .active || window.step(at: instant, checking: stillChecking) != .poll)
                }
            }
        }
    }
}

@MainActor
private struct LocalPerformancePanel: View {
    let firstInterfaceSeconds: TimeInterval?
    let settingsVisible: Bool
    let workspace: NativeWorkspace?
    let store: DemoStore?
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var sample: LocalPerformanceSample?
    @State private var cpuUsage: Double?
    @State private var diskWrites: LocalDiskWriteInterval?

    private var sampling: Bool { visible && settingsVisible && scenePhase == .active }

    var body: some View {
        Form {
            Section {
                LabeledContent("CPU 占用", value: sampling ? cpuUsage?.formatted(.percent.precision(.fractionLength(1))) ?? "—" : "—")
                LabeledContent("驻留内存", value: format(sampling ? sample?.residentBytes : nil))
                LabeledContent("物理内存占用", value: format(sampling ? sample?.footprintBytes : nil))
                LabeledContent("首次界面就绪", value: firstInterfaceSeconds.map {
                    Duration.seconds($0).formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated))
                } ?? "—")
            } header: {
                Text("小而美进程")
            } footer: {
                Text("仅在查看此页时每 2 秒采样，单核满载为 100%。不读取其他 App，不保存或上传测量结果。")
            }
            Section {
                if sampling, let diskWrites {
                    LabeledContent("逻辑写入量", value: format(diskWrites.bytes, style: .file))
                    LabeledContent("报告时段", value: (diskWrites.start..<diskWrites.end)
                        .formatted(.interval.year().month().day().hour().minute()))
                } else {
                    Text("iOS 暂未提供写入报告").foregroundStyle(.secondary)
                }
            } header: {
                Text("小而美磁盘写入")
            } footer: {
                Text("iOS 定期提供逻辑写入量，不是实时读写量，也不等于实际写入存储设备的字节数。")
            }
            if let store, let workspace, workspace.canManageLocalStorage(in: store) {
                Section {
                    NavigationLink {
                        LocalStorageSettings(store: store, workspace: workspace)
                            .id(ObjectIdentifier(store))
                    } label: {
                        Label("本机存储", systemImage: "internaldrive")
                    }
                }
            }
        }
        .navigationTitle("本机性能")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { visible = true }
        .onDisappear { visible = false; sample = nil; cpuUsage = nil; diskWrites = nil }
        .task(id: sampling) {
            guard !Task.isCancelled else { return }
            sample = nil
            cpuUsage = nil
            diskWrites = nil
            guard sampling else { return }
            var previous: LocalPerformanceSample?
            while !Task.isCancelled {
                let next = LocalPerformanceSample.read()
                cpuUsage = previous.flatMap { next.cpuUsage(since: $0) }
                sample = next
                previous = next
                let report = LocalDiskWriteReports.shared.sample()
                if diskWrites != report { diskWrites = report }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func format(_ bytes: UInt64?, style: ByteCountFormatter.CountStyle = .memory) -> String {
        guard let bytes, let count = Int64(exactly: bytes) else { return "—" }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: style)
    }
}

@MainActor
private struct LocalStorageSettings: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scenePhase
    @State private var packUsage: StickerPackCache.Usage?
    @State private var usage: NativeWorkspace.LocalStorageUsage?
    @State private var confirmMedia = false
    @State private var confirmPacks = false
    @State private var confirmRecalls = false
    @State private var refreshToken = UUID()
    @State private var feedback: String?

    private var available: Bool {
        scenePhase == .active && workspace.canManageLocalStorage(in: store)
    }

    var body: some View {
        Form {
            if available {
                Section {
                    footprint("收件箱文件", usage?.inbox)
                    LabeledContent("本机会话", value: "\(store.chats.count) 个")
                    LabeledContent("已同步消息", value: "\(store.syncedMessageCount) 条")
                    LabeledContent("本机记录额度", value: "\(store.snapshot.messages.count) / \(InboxSnapshot.maxMessages)")
                    if store.status == .storageLimit {
                        Label("已触及本机记录存储上限", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("本机聊天")
                } footer: {
                    Text("额度按当前账户的全部会话合计，包含已同步消息和本机发送记录，不是媒体大小。触及记录数或收件箱容量上限时，新的同步批次不会写入，进度停在上一次成功的位置；不会覆盖旧消息。清理媒体缓存不会减少记录数。")
                }
                Section {
                    footprint("媒体文件缓存", usage?.media)
                    footprint("聊天表情原件", usage?.stickers)
                    footprint("头像缓存", usage?.avatars)
                    footprint("遗留临时文件", usage?.abandoned)
                    LabeledContent("当前内存媒体", value: size(Int64(workspace.automaticMediaCachedBytes)))
                    LabeledContent("已结束的下载记录", value: "\(workspace.completedLocalDownloadCount) 条")
                    Button("清理全部可重建缓存", role: .destructive) { confirmMedia = true }
                        .disabled(workspace.cleaningLocalStorage)
                        .alert("清理本机缓存？", isPresented: $confirmMedia) {
                            Button("清理缓存", role: .destructive) {
                                Task {
                                    let issues = await workspace.clearAllLocalCaches(in: store)
                                    guard available else { return }
                                    feedback = issues.isEmpty ? "已清理可重建缓存。" : "未完成：" + issues.joined(separator: "、")
                                    refresh()
                                }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("清理当前账户的媒体、聊天表情、已下载表情包、头像及下载记录，并移除 App 遗留临时文件。保留聊天、登录、草稿、在用文件和待确认的表情包。")
                        }
                } header: {
                    Text("可重建缓存")
                } footer: {
                    Text("不会删除微信中的内容、收藏或已导出到「文件」和「照片」的副本。缓存会在需要时重新生成。")
                    Text("磁盘占用按系统分配的文件块统计，不等于清理时可释放的空间。")
                }
                Section {
                    footprint("本机表情包", usage?.packs)
                    if let packUsage {
                        LabeledContent("已下载", value: String(localized: "stickers.local.count", defaultValue: "\(packUsage.count) 个"))
                        if packUsage.protectedCount > 0 {
                            LabeledContent("待确认，保留", value: String(localized: "stickers.local.count", defaultValue: "\(packUsage.protectedCount) 个"))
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
                if store.localRecallHistoryEnabled {
                    Section("本机撤回快照") {
                        LabeledContent("已保留副本", value: "\(store.localRecallSnapshotCount) 条")
                        Button("清理撤回快照", role: .destructive) { confirmRecalls = true }
                            .disabled(store.localRecallSnapshotCount == 0 || workspace.cleaningLocalStorage)
                            .alert("清理撤回快照？", isPresented: $confirmRecalls) {
                                Button("清理快照", role: .destructive) {
                                    guard available else { return }
                                    feedback = store.clearLocalRecallHistory() ? "已清理本机撤回快照。" : "未能清理撤回快照。"
                                    refresh()
                                }
                                Button("取消", role: .cancel) {}
                            } message: { Text("只删除此设备保存的撤回内容副本，不会恢复或删除会话中的消息。") }
                    }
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
                confirmRecalls = false
                feedback = nil
            }
        }
        .task(id: available ? refreshToken : nil) {
            guard available else { return }
            let result = await workspace.localStorageUsage(in: store)
            if available && !Task.isCancelled { usage = result }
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
        case .cleared(let count): feedback = String(localized: "stickers.local.cleared", defaultValue: "已清理 \(count) 个本机副本。")
        case .busy: feedback = String(localized: "表情库正在处理另一项操作，请稍后再试。")
        case .incomplete: feedback = String(localized: "未能完成清理，请查看剩余数量后重试。")
        case .unavailable: feedback = String(localized: "当前账号不可用，未清理。")
        }
        refresh()
    }
}

@MainActor
private struct MediaDownloadSettings: View {
    let workspace: NativeWorkspace
    @State private var failed = false

    var body: some View {
        Form {
            if workspace.phase == .connected {
                Section {
                    Toggle("自动加载聊天预览", isOn: Binding(
                        get: { workspace.mediaPolicy.visiblePreviewsEnabled },
                        set: { enabled in
                            var next = workspace.mediaPolicy
                            next.loadVisiblePreviews = enabled
                            failed = !workspace.changeMediaPolicy(next)
                        }
                    ))
                    Picker("完整媒体自动下载", selection: Binding(
                        get: { workspace.mediaPolicy.mode },
                        set: { set(mode: $0) }
                    )) {
                        ForEach(MediaDownloadPolicy.Mode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
                    }
                    if workspace.mediaPolicy.mode != .off {
                        Picker("单项大小上限", selection: Binding(
                            get: { workspace.mediaPolicy.limitBytes },
                            set: { set(limit: $0) }
                        )) {
                            ForEach(MediaDownloadPolicy.limits, id: \.self) { bytes in
                                Text("\(bytes / MediaDownloadPolicy.mib) MiB").tag(bytes)
                            }
                        }
                    }
                    if failed { Text("设置未能保存，仍使用原设置。").font(.footnote).foregroundStyle(.secondary) }
                } footer: {
                    Text("打开的会话会先加载可视范围内的图片、表情和视频封面。完整媒体设为手动时，小预览仍可在 Wi-Fi 自动加载；可单独关闭。低数据模式不自动联网，「任何可用网络」可能使用蜂窝数据。")
                }
                if workspace.mediaPolicy.visiblePolicy.mode != .off {
                    Section("本次连接") {
                        if let active = workspace.automaticMediaActivity.active {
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

    private func set(mode: MediaDownloadPolicy.Mode? = nil, limit: UInt64? = nil) {
        var next = workspace.mediaPolicy
        if let mode { next.mode = mode }
        if let limit { next.limitBytes = limit }
        failed = !workspace.changeMediaPolicy(next)
    }
}

private struct AutomaticMediaStatusRow: View {
    let status: AutomaticMediaActivity.Row

    var body: some View {
        let title = status.id.kind.title
        Group {
            switch status.phase {
            case .fetching:
                ProgressView(String(localized: "media.auto.staging", defaultValue: "正在下载并校验\(title)"))
            case .receiving(let bytes, let total):
                ProgressView(value: Double(bytes), total: Double(total)) {
                    Text(String(localized: "media.auto.downloading", defaultValue: "正在下载\(title)"))
                } currentValueLabel: {
                    Text("\(size(bytes)) / \(size(total))").monospacedDigit()
                }
            case .verifying:
                ProgressView(String(localized: "media.auto.verifying", defaultValue: "已收齐，正在校验\(title)"))
            case .unavailable:
                Label(String(localized: "media.auto.failed", defaultValue: "\(title)未能自动下载"), systemImage: "exclamationmark.circle")
                    .accessibilityHint("可以打开原消息尝试手动获取")
            case .connectionLimit:
                Label(String(localized: "media.auto.limit", defaultValue: "\(title)未下载：已达本次连接上限"), systemImage: "pause.circle")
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

@MainActor
private struct ContactsDirectory: View {
    let store: DemoStore
    var workspace: NativeWorkspace? = nil
    @State private var query = ""
    @State private var category: ConversationCategory = .direct
    private let categories: [ConversationCategory] = [.group, .direct, .service, .official]

    private func title(for category: ConversationCategory) -> String {
        switch category {
        case .group: String(localized: "群聊")
        case .direct: String(localized: "联系人")
        case .service: String(localized: "服务号")
        case .official: String(localized: "公众号")
        }
    }

    private func prioritizeCategory() {
        if category == .service || category == .official {
            workspace?.prioritizeDirectoryBusinessTypes(in: store)
        }
    }

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock", description: Text(String(localized: "重新连接后可查看通讯录。")))
            } else {
                let rows = store.categorizedDirectory(query)[category] ?? []
                List {
                    Section {
                        Picker("通讯录分类", selection: $category) {
                            ForEach(categories) { item in
                                Text(title(for: item)).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        if category == .official {
                            Text("这里显示已识别的公众号和订阅类账号。")
                        }
                    }
                    if let workspace {
                        Section {
                            NavigationLink {
                                IncomingFriendsPanel(workspace: workspace, store: store)
                            } label: {
                                Label(String(localized: "新的朋友"), systemImage: "person.crop.circle.badge.plus")
                            }
                            NavigationLink {
                                FriendRequestPanel(workspace: workspace, store: store)
                            } label: {
                                Label(String(localized: "添加好友"), systemImage: "person.badge.plus")
                            }
                            NavigationLink {
                                GroupCreationPanel(store: store, workspace: workspace) { room in
                                    Conversation(chat: room, store: store, native: workspace)
                                }
                            } label: {
                                Label(String(localized: "新建群聊"), systemImage: "person.2.badge.plus")
                            }
                            Button {
                                Task { await workspace.refreshDirectory() }
                            } label: {
                                if store.directoryStatus == .loading {
                                    ProgressView(store.directoryStatus.title)
                                } else {
                                    Label(store.directoryStatus.title, systemImage: "arrow.clockwise")
                                }
                            }
                            .disabled(store.directoryStatus == .loading)
                        } footer: {
                            if workspace.updatingContactChanges {
                                Text(String(localized: "正在同步联系人变更。"))
                            } else if workspace.updatingDirectoryNames {
                                Text(String(localized: "正在补齐联系人与群聊名称。"))
                            } else if store.directoryStatus == .partial {
                                Text(String(localized: "已保存当前页，可以继续同步。"))
                            }
                        }
                    }
                    if rows.isEmpty {
                        ContentUnavailableView(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? String(localized: "此分类暂无记录") : String(localized: "没有匹配结果"),
                            systemImage: query.isEmpty ? "person.2" : "magnifyingglass")
                    } else {
                        section(title(for: category), rows)
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: String(localized: "搜索此分类的名称或账号"))
                .onAppear(perform: prioritizeCategory)
                .onChange(of: category) { _, _ in prioritizeCategory() }
            }
        }
        .navigationTitle(String(localized: "通讯录"))
    }

    @ViewBuilder
    private func section(_ title: String, _ rows: [Chat]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { chat in
                    NavigationLink {
                        DirectoryDetail(chat: chat, store: store, workspace: workspace)
                    } label: {
                        HStack(spacing: 11) {
                            Avatar(chat: chat, size: 36, store: store, workspace: workspace)
                            Text(store.currentTitle(chat)).lineLimit(2)
                        }
                    }
                    .onAppear { workspace?.prioritizeContactName(chat, in: store) }
                }
            }
        }
    }
}

@MainActor
private struct DirectoryDetail: View {
    let chat: Chat
    let store: DemoStore
    var workspace: NativeWorkspace? = nil
    @State private var memberQuery = ""
    @State private var fetching = false
    @State private var failed = false

    private var visible: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        Group {
            if !visible {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock", description: Text(String(localized: "重新连接后可查看资料。")))
            } else {
                List {
                    Section {
                        HStack(spacing: 13) {
                            Avatar(chat: chat, size: 58, store: store, workspace: workspace)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(store.currentTitle(chat)).font(.headline)
                                Text(chat.id)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 5)
                        NavigationLink {
                            Conversation(chat: chat, store: store, native: workspace)
                        } label: {
                            Label(chat.group && !store.canMessageIdentity(chat.id) ? String(localized: "查看聊天记录") : String(localized: "发消息"), systemImage: "bubble.left")
                        }
                        if store.canReadLocalThread(chat.id) {
                            NavigationLink {
                                ConversationMediaShelf(chat: chat, store: store, workspace: workspace) { thread, key in
                                    Conversation(chat: thread, store: store, native: workspace, initialSearchTarget: key)
                                }
                            } label: {
                                Label(String(localized: "聊天文件与媒体"), systemImage: "photo.on.rectangle")
                            }
                            NavigationLink {
                                LocalConversationReaderPanel(title: store.currentTitle(chat), makeReader: {
                                    if let workspace { return workspace.localReader(for: chat.id, in: store) }
                                    return LocalConversationReader(store: store, thread: chat.id) { true }
                                }) { key in
                                    Conversation(chat: chat, store: store, native: workspace, initialSearchTarget: key)
                                }
                            } label: {
                                Label(String(localized: "本机会话检索"), systemImage: "text.magnifyingglass")
                            }
                        }
                        if let workspace {
                            VoiceDialButton(workspace: workspace, store: store, chat: chat)
                        }
                        if let workspace, !chat.group, chat.id != workspace.account, ContactRemarkSnapshot.validPeer(chat.id) {
                            NavigationLink {
                                ContactRemarkPanel(peer: chat.id, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "设置备注"), systemImage: "pencil.line")
                            }
                            NavigationLink {
                                ContactPrivacyPanel(chat: chat, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "朋友权限"), systemImage: "hand.raised")
                            }
                            NavigationLink {
                                ContactRemovalPanel(chat: chat, store: store, workspace: workspace)
                            } label: {
                                Label(String(localized: "删除联系人"), systemImage: "person.crop.circle.badge.minus")
                                    .foregroundStyle(.red)
                            }
                        }
                        if let workspace, ThreadPreferences.validThread(chat.id), store.canMessageIdentity(chat.id) {
                            NavigationLink {
                                ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
                            } label: { Label(String(localized: "聊天设置"), systemImage: "bell.badge") }
                        }
                        if let workspace, chat.group, GroupCreationDraft.validRoom(chat.id) {
                            NavigationLink {
                                GroupManagementPanel(chat: chat, store: store, workspace: workspace)
                            } label: { Label(String(localized: "群管理"), systemImage: "person.2.badge.gearshape") }
                        }
                        if let workspace, !chat.group || chat.id.hasSuffix("@chatroom") {
                            Button {
                                fetching = true
                                failed = false
                                Task {
                                    let ok = if chat.group { await workspace.refreshRoster(chat.id) }
                                        else { await workspace.refreshContact(chat.id) }
                                    fetching = false
                                    failed = !ok
                                }
                            } label: {
                                if fetching { ProgressView(String(localized: "正在更新")) }
                                else { Label(chat.group ? String(localized: "更新群成员") : String(localized: "更新联系人资料"), systemImage: "arrow.clockwise") }
                            }
                            .disabled(fetching)
                            if failed { Text(String(localized: "暂时无法更新，已保留原资料")).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                    if chat.group {
                        if let roster = store.roster(for: chat.id) {
                            let rows = store.matchingGroupMembers(roster.members, query: memberQuery)
                            Section(roster.complete ? String(localized: "chat.roster.count", defaultValue: "群成员 · \(roster.members.count) 人") : String(localized: "群成员缓存（名单不完整）")) {
                                TextField(String(localized: "搜索群成员"), text: $memberQuery)
                                    .accessibilityLabel(String(localized: "搜索群成员"))
                                if rows.isEmpty { Text(String(localized: "未找到成员")).foregroundStyle(.secondary) }
                                ForEach(rows) { member in
                                    HStack {
                                        Avatar(chat: .init(id: member.id, title: member.displayName,
                                                           symbol: "person.fill", tint: 0, group: false),
                                               size: 28, store: store, workspace: workspace, room: chat.id)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(member.displayName).lineLimit(2)
                                            let details = store.memberSearchDetails(member)
                                            if !details.isEmpty {
                                                Text(verbatim: details.joined(separator: " · "))
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                        Spacer()
                                        if let role = member.role {
                                            Text(role.title).font(.caption.weight(.semibold))
                                                .padding(.horizontal, 7).padding(.vertical, 4)
                                                .background(Color.teal.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                        } else {
                            Section(String(localized: "群成员")) { Text(String(localized: "暂无可用成员资料")).foregroundStyle(.secondary) }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(chat.group ? String(localized: "群聊详情") : String(localized: "联系人"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct AccountPanel: View {
    let connection: AccountConnection
    let inbox: DemoStore
    @State private var networkCheck: NetworkCheck = .idle

    private enum NetworkCheck: Equatable {
        case idle, running, passed, failed
    }

    var body: some View {
        List {
            Section {
                HStack(alignment: .center, spacing: 13) {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.teal)
                        .frame(width: 50, height: 50)
                        .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(connection.phase.title).font(.headline)
                        Text("本机测试 · 不连接微信")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            }
            Section {
                switch connection.phase {
                case .idle, .failed:
                    Button { connection.begin() } label: {
                        Label("开始本机会话测试", systemImage: "link")
                    }
                case .preparing, .confirming:
                    ProgressView(connection.phase.title)
                    cancel
                case .awaiting(let challenge):
                    LabeledContent("模拟确认截止", value: challenge.expiresAt.formatted(date: .omitted, time: .standard))
                    Button { connection.confirm() } label: {
                        Label("模拟用户确认", systemImage: "checkmark.shield")
                    }
                    cancel
                case .connected:
                    Button {
                        if connection.acceptsInbox(account: inbox.snapshot.account) { inbox.refresh() }
                    } label: {
                        Label("同步本机会话", systemImage: "arrow.clockwise")
                    }
                    .disabled(!connection.acceptsInbox(account: inbox.snapshot.account))
                    Button("断开本机会话", role: .destructive) { connection.disconnect() }
                case .suspended, .reconnecting:
                    ProgressView(connection.phase.title)
                    Button("断开本机会话", role: .destructive) { connection.disconnect() }
                }
            } footer: {
                Text("测试不会创建真实登录、发送消息或读取其他 App 的数据。正在确认时切到后台，当前请求会取消。")
            }

            Section {
                Button {
                    guard networkCheck != .running else { return }
                    networkCheck = .running
                    Task {
                        let ok = await Task.detached(priority: .userInitiated) { xm_loopback_check() == 1 }.value
                        networkCheck = ok ? .passed : .failed
                    }
                } label: {
                    switch networkCheck {
                    case .running: ProgressView("正在检查")
                    case .passed: Label("再次检查", systemImage: "checkmark.circle")
                    case .failed: Label("重试本机检查", systemImage: "arrow.clockwise")
                    case .idle: Label("检查本机传输", systemImage: "stethoscope")
                    }
                }
                .disabled(networkCheck == .running)
                if networkCheck == .passed || networkCheck == .failed {
                    LabeledContent("结果", value: networkCheck == .passed ? "TCP 与 HTTP 通过" : "本机连接未通过")
                }
            } footer: {
                Text("仅在这台设备内建立短暂测试连接，不会访问局域网、互联网或微信。")
            }
        }
        .navigationTitle("账户会话")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            switch connection.phase {
            case .preparing, .awaiting, .confirming: connection.disconnect()
            default: break
            }
        }
    }

    private var cancel: some View {
        Button("取消本次确认", role: .cancel) { connection.disconnect() }
    }
}

@MainActor
private struct NewConversationPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 48

    private var available: Bool {
        scene == .active && workspace.phase == .connected && workspace.inbox === store && store.hasOpenLiveInbox
    }

    var body: some View {
        Group {
            if available {
                List {
                    Section {
                        NavigationLink {
                            GroupCreationPanel(store: store, workspace: workspace) { chat in
                                Conversation(chat: chat, store: store, native: workspace)
                            }
                        } label: {
                            Label(String(localized: "新建群聊"), systemImage: "person.2.badge.plus")
                        }
                        NavigationLink {
                            FriendRequestPanel(workspace: workspace, store: store)
                        } label: {
                            Label(String(localized: "添加好友"), systemImage: "person.badge.plus")
                        }
                    }
                    Section(String(localized: "发起私聊")) {
                        let matches = store.newDirectChatCandidates(query)
                        if matches.isEmpty {
                            if PeerSearchQuery(query).isEmpty {
                                ContentUnavailableView(String(localized: "暂无可选联系人"), systemImage: "person.crop.circle",
                                                       description: Text(String(localized: "同步通讯录后即可选择联系人。")))
                                Button {
                                    guard available else { return }
                                    Task { await workspace.refreshDirectory() }
                                } label: {
                                    if store.directoryStatus == .loading { ProgressView(String(localized: "正在同步通讯录")) }
                                    else { Label(String(localized: "同步通讯录"), systemImage: "arrow.clockwise") }
                                }
                                .disabled(store.directoryStatus == .loading)
                            } else {
                                ContentUnavailableView(String(localized: "没有匹配联系人"), systemImage: "magnifyingglass",
                                                       description: Text(String(localized: "试试备注、昵称或账号标识。")))
                            }
                        }
                        ForEach(matches.prefix(limit)) { row in
                            NavigationLink {
                                if available, let chat = store.newDirectChat(row.id) {
                                    Conversation(chat: chat, store: store, native: workspace)
                                } else {
                                    ContentUnavailableView(String(localized: "联系人已不可打开"), systemImage: "lock")
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(chat: row, size: 38, store: store, workspace: workspace)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: row.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                        let details = store.pickerSecondaryNames(for: row)
                                        if row.title != row.id || !details.isEmpty {
                                            Text(verbatim: (details + [row.id]).joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                    }
                                }
                                .frame(minHeight: 44)
                            }
                        }
                        if matches.count > limit { Button(String(localized: "显示更多联系人")) { limit += 48 } }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: String(localized: "备注、昵称或账号"))
            } else {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock",
                                       description: Text(String(localized: "重新连接当前账号后可新建聊天。")))
            }
        }
        .navigationTitle(String(localized: "新建聊天"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: query) { limit = 48 }
        .onChange(of: scene) { if scene == .background { query = ""; limit = 48 } }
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
        guard workspace == nil || lease != nil else { return nil }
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
                ContentUnavailableView(String(localized: "搜索词太长"), systemImage: "text.magnifyingglass",
                                       description: Text(String(localized: "请试试姓名、微信号或一小段消息。")))
            }
        }
        .listStyle(.plain)
        .navigationTitle(workspace == nil ? "小而美" : String(localized: "消息"))
        .toolbar {
            if let workspace {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        NewConversationPanel(store: store, workspace: workspace)
                    } label: {
                        Label(String(localized: "新建聊天"), systemImage: "square.and.pencil")
                    }
                }
            }
        }
        .searchable(text: $query, prompt: String(localized: "搜索联系人、群聊、消息"))
        .onChange(of: query) { _, newValue in
            resetSearchPages()
            if InboxSearchScope.term(newValue) == nil { searchScope = .all }
        }
        .onChange(of: searchScope) { _, _ in resetSearchPages() }
        .onChange(of: categories) { _, _ in messageLimit = 20 }
        .refreshable {
            if let workspace {
                await workspace.refresh()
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
    }

    @ViewBuilder
    private var inboxRows: some View {
        let listing = store.conversationListing("", categories: categories)
        if workspace == nil {
            InboxOverview(store: store)
                .listRowSeparator(.hidden)
                .listRowInsets(.init(top: 5, leading: 16, bottom: 6, trailing: 16))
        } else if store.status == .storageLimit {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "本机收件箱已达上限")).font(.subheadline.weight(.semibold))
                    Text(String(localized: "已暂停自动同步。现有消息和同步进度均已保留。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "internaldrive").foregroundStyle(.orange)
            }
            .padding(.vertical, 5)
        } else if let workspace, store.moreMessagesPending {
            if workspace.syncing {
                ProgressView(String(localized: "正在接着同步…"))
                    .frame(minHeight: 44)
            } else {
                Button {
                    Task { await workspace.refresh() }
                } label: {
                    Label(store.status == .failed ? String(localized: "重试同步 · 已保存的进度不变") : String(localized: "继续同步剩余消息"),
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
                        Text(String(localized: "文件传输助手")).font(.subheadline.weight(.semibold))
                        Text(String(localized: "给自己的微信账号发送文件和消息"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: helper.symbol).foregroundStyle(.tint)
                }
                .frame(minHeight: 44)
            }
            .accessibilityHint(String(localized: "打开会话，不会自动发送"))
        }
        NavigationLink {
            LocalMentionHistory(store: store, workspace: workspace) { chat, key in
                Conversation(chat: chat, store: store, native: workspace, initialSearchTarget: key)
            }
        } label: {
            Label(String(localized: "群聊提及"), systemImage: "at.circle")
                .font(.subheadline.weight(.semibold))
        }
        if let workspace, listing.unclassifiedCount > 0, !categories.isDisjoint(with: [.official, .service]) {
            Button {
                Task { await loadMetadata(retry: true) }
            } label: {
                if metadataBusy {
                    ProgressView(String(localized: "正在核对账号资料…"))
                } else {
                    Label(metadataNote ?? String(localized: "补充公众号和服务号资料"), systemImage: "arrow.clockwise")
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
        directoryResults(results.contacts, as: .contacts, title: String(localized: "通讯录"), subtitle: String(localized: "联系人资料"))
        directoryResults(results.groups, as: .groups, title: String(localized: "群聊"), subtitle: String(localized: "打开群聊"))
        if searchScope.includes(.messages) {
            if !categories.isEmpty {
                Button {
                    categories = []
                } label: {
                    let choices = ConversationCategory.allCases.filter { categories.contains($0) }.map(\.title)
                    let names = ListFormatter.localizedString(byJoining: choices)
                    Label(String(localized: "chat.search.category", defaultValue: "聊天记录范围：\(names) · 清除"),
                          systemImage: "line.3.horizontal.decrease.circle")
                }
                .font(.footnote)
            }
            messageResults(results.messages, count: results.messageCount)
        }
        directoryResults(results.others, as: .others, title: String(localized: "其他会话"), subtitle: String(localized: "来自本机聊天记录"))
        if let workspace, !results.requests.isEmpty {
            Section(String(localized: "chat.search.requests", defaultValue: "好友申请 · \(results.requests.count)")) {
                ForEach(results.requests.prefix(limit(for: .requests))) { result in
                    NavigationLink {
                        IncomingFriendDetail(peer: result.peer, workspace: workspace, store: store)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: result.peer).font(.subheadline.weight(.semibold))
                                Text(verbatim: result.greeting.isEmpty ? String(localized: "查看好友申请") : result.greeting)
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                            }
                        } icon: {
                            Image(systemName: "person.crop.circle.badge.plus").foregroundStyle(.teal)
                        }
                    }
                }
                moreRows(.requests, count: results.requests.count, title: String(localized: "好友申请"))
            }
        }
        if results.isEmpty {
            ContentUnavailableView(String(localized: "未找到本机结果"), systemImage: "magnifyingglass",
                                   description: Text(String(localized: "可以切换分类，或试试其他关键词。")))
                .listRowSeparator(.hidden)
        }
        if searchScope.includes(.others), let workspace, workspace.phase == .connected,
           workspace.inbox === store, FriendDiscovery.validQuery(term) {
            Section {
                NavigationLink {
                    FriendRequestPanel(workspace: workspace, store: store, initialQuery: term)
                } label: {
                    Label(String(localized: "在微信中查找账号"), systemImage: "person.badge.plus")
                }
            } footer: {
                Text(String(localized: "搜索词不会自动发送给微信。联机查找需在下一页确认。"))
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
        .accessibilityLabel(String(localized: "搜索范围"))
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
                                Text(chat.isFileTransfer ? String(localized: "给自己的微信账号发送文件和消息") : subtitle)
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
            Section(String(localized: "chat.search.messages", defaultValue: "聊天记录 · \(count)")) {
                ForEach(hits) { result in
                    NavigationLink {
                        Conversation(chat: result.chat, store: store, native: workspace, initialSearchTarget: result.id)
                    } label: {
                        ConversationSearchRow(result: result, store: store, workspace: workspace)
                    }
                    .accessibilityHint(String(localized: "在聊天中定位这条消息"))
                }
                if hits.count < count {
                    Button(String(localized: "显示更多聊天记录")) { messageLimit = hits.count + min(20, count - hits.count) }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    @ViewBuilder
    private func moreRows(_ section: SearchSection, count: Int, title: String) -> some View {
        if limit(for: section) < count {
            Button(String(localized: "chat.search.more", defaultValue: "显示更多\(title)")) { resultLimits[section] = min(count, limit(for: section) + 12) }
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
                        Label(String(localized: "标为已读"), systemImage: "checkmark.bubble")
                    }
                    .tint(.teal)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if workspace == nil {
                    Button { store.togglePin(chat.id) } label: {
                        Label(store.isPinned(chat.id) ? String(localized: "取消置顶") : String(localized: "置顶"),
                              systemImage: store.isPinned(chat.id) ? "pin.slash" : "pin")
                    }
                    .tint(.indigo)
                }
            }
        }
    }

    private func filters(_ listing: ConversationListing) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(String(localized: "全部"), count: listing.totalUnread, selected: categories.isEmpty) {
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
        .accessibilityLabel(String(localized: "会话分类，可多选"))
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
        .accessibilityValue(String(localized: "chat.unread", defaultValue: "\(count) 条未读"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var emptyState: some View {
        if !categories.isEmpty {
            ContentUnavailableView {
                Label(String(localized: "没有符合筛选条件的会话"), systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button(String(localized: "清除分类")) { categories = [] }
            }
        } else if workspace?.syncing == true {
            ProgressView(String(localized: "正在同步会话…"))
        } else if store.status == .failed {
            ContentUnavailableView(String(localized: "同步未完成"), systemImage: "tray", description: Text(String(localized: "下拉重试。")))
        } else {
            ContentUnavailableView(String(localized: "暂无会话"), systemImage: "tray")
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
            metadataNote = attempted.isEmpty ? String(localized: "资料暂未更新，轻点重试") : String(localized: "还有账号资料未核实，继续查询")
        }
    }
}

private extension InboxSearchScope {
    var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .contacts: String(localized: "联系人")
        case .groups: String(localized: "群聊")
        case .messages: String(localized: "消息")
        case .others: String(localized: "其他")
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
        case .direct: String(localized: "私聊")
        case .group: String(localized: "群聊")
        case .official: String(localized: "公众号")
        case .service: String(localized: "服务号")
        }
    }
}

private struct InboxOverview: View {
    let store: DemoStore

    private var subtitle: String {
        if store.status == .failed { return String(localized: "请重试，已有记录未改动") }
        if store.unreadCount > 0 { return String(localized: "chat.unread.demo", defaultValue: "\(store.unreadCount) 条未读 · 本机样本") }
        return String(localized: "下拉刷新本机样本，不连接微信")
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
            .accessibilityLabel(String(localized: "同步演示消息"))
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
private struct Avatar: View {
    let chat: Chat
    var size: CGFloat = 46
    var store: DemoStore? = nil
    var workspace: NativeWorkspace? = nil
    var room: String? = nil
    @State private var loaded: (request: ContactAvatarRequest, image: UIImage)?

    private var color: Color {
        switch chat.tint {
        case 1: .indigo
        case 2: .blue
        case 3: .orange
        default: .teal
        }
    }

    var body: some View {
        let request = store.flatMap { workspace?.avatarRequest(peer: chat.id, room: room, store: $0) }
        let shape = RoundedRectangle(cornerRadius: size * 0.29)
        return Group {
            if let loaded, loaded.request == request {
                Image(uiImage: loaded.image).resizable().scaledToFill()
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
            .task(id: request) {
                guard !Task.isCancelled else { return }
                loaded = nil
                guard let request, let workspace, let store else { return }
                if let image = workspace.cachedAvatar(request, store: store) {
                    loaded = (request, image)
                }
                while !Task.isCancelled,
                      workspace.avatarRequest(peer: chat.id, room: room, store: store) == request {
                    let result = await workspace.loadAvatar(request, store: store)
                    guard !Task.isCancelled,
                          workspace.avatarRequest(peer: chat.id, room: room, store: store) == request else { return }
                    if let image = result.image { loaded = (request, image) }
                    do { try await Task.sleep(for: result.refreshAfter) }
                    catch { return }
                }
            }
    }
}

private struct ChatRow: View {
    let chat: Chat
    let latest: ChatMessage?
    let unread: Int
    let pinned: Bool
    var muted = false
    let store: DemoStore
    let workspace: NativeWorkspace?

    private var semantics: String {
        let labels = [
            pinned ? String(localized: "已置顶") : nil,
            muted ? String(localized: "消息免打扰") : nil,
            unread > 0 ? String(localized: "chat.unread", defaultValue: "\(unread) 条未读") : nil,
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
                    if let latest {
                        Text(latest.date, format: .dateTime.month().day())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    if store.savedComposerDraft(in: chat.id) != nil {
                        Text(String(localized: "草稿"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    Text(verbatim: WeChatEmojiDisplay.bundled.render(latest?.body ?? String(localized: "暂无消息")))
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
}

@MainActor
/// Lazy construction is not visibility: measure the scroll viewport and
/// require a brief stay on-screen so a fast fling cannot queue old media.
private struct VisibleHistoryMedia: ViewModifier {
    let row: ChatMessage
    let store: DemoStore
    let workspace: NativeWorkspace?
    let enabled: Bool

    @State private var reader = UUID()
    @State private var visible = false

    @ViewBuilder func body(content: Content) -> some View {
        if let workspace, AutomaticMediaItem.supportsVisibleHistory(row) || row.attachedImage?.protectedPacket != nil {
            let policy = workspace.mediaPolicy
            let requested = visible && enabled && workspace.phase == .connected ? row : nil
            content
                .mediaRowVisibility { showing in
                    visible = showing
                    if !showing { workspace.withdrawVisibleHistoryMedia(reader: reader, in: store) }
                }
                .task(id: Demand(row: requested, policy: policy)) {
                    guard !Task.isCancelled else { return }
                    workspace.withdrawVisibleHistoryMedia(reader: reader, in: store)
                    guard let requested else { return }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard !Task.isCancelled else { return }
                    await workspace.restoreVisibleCachedMedia(requested.key, in: store)
                    guard !Task.isCancelled else { return }
                    workspace.prefetchVisibleHistoryMedia(requested.key, reader: reader, in: store)
                }
                .onChange(of: workspace.automaticMediaWaiting < MediaDownloadPolicy.maxQueued) { _, hasRoom in
                    // A row that remained visible while the queue was full
                    // doesn't receive another geometry event.
                    if hasRoom, let requested { workspace.prefetchVisibleHistoryMedia(requested.key, reader: reader, in: store) }
                }
                .onDisappear { workspace.withdrawVisibleHistoryMedia(reader: reader, in: store) }
        } else {
            content
        }
    }

    private struct Demand: Equatable {
        let row: ChatMessage?
        let policy: MediaDownloadPolicy
    }
}

private struct Conversation: View {
    let chat: Chat
    let store: DemoStore
    var native: NativeWorkspace? = nil
    var initialSearchTarget: MessageKey? = nil
    var localLinkKind: LocalChatDestination.Kind? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var draft = ""
    @State private var restoredComposerDraft = false
    @State private var composerDraftRevision: UUID?
    @State private var composerDraftConflict = false
    @State private var composerDraftNotSaved = false
    @State private var confirmReloadComposer = false
    @State private var assistantDraft: LocalReplyDraft?
    @State private var confirmReadSync = false
    @State private var readBoundary: ConversationReadBoundary?
    @State private var readFeedback: String?
    @State private var showReadFeedback = false
    @State private var syncingRead = false
    @State private var invalid = false
    @State private var confirmEveryoneSend = false
    @State private var queuedCancellationError: String?
    @State private var confirmRecall = false
    @State private var pendingRecall: RecallPrompt?
    @State private var recallNotice = false
    @State private var pending: PendingSend?
    @State private var highlightedOrigin: String?
    @State private var dismissedSearchTarget = false
    @State private var alignedSearchTarget: MessageKey?
    @State private var timeline = ConversationTimeline()
    @State private var timelineEdge = ConversationTimelineEdge()
    @State private var firstVisibleMessage: MessageKey?
    @State private var timelineJump: TimelineJump?
    @State private var notificationReader = UUID()
    @State private var isReadingForNotification = false
    @State private var quoting: MessageKey?
    @State private var mentioning: [String] = []
    @State private var mentioningEveryone = false
    @State private var chooseMembers = false
    @State private var galleryEntry: ConversationMediaEntry?
    @State private var galleryOrigin: MessageKey?
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var chooseOriginalPhoto = false
    @State private var selectedOriginalPhotos: [PhotosPickerItem] = []
    @State private var attachmentReview: ConversationAttachmentDraft?
    @State private var reviewedComposerText: ConversationComposerDraft?
    @State private var attachmentSendTask: Task<Void, Never>?
    @State private var attachmentError: String?
    @State private var photoImportID: UUID?
    @State private var openingPhoto = false
    @State private var pictureError: String?
    @State private var chooseSticker = false
    @State private var shareLink = false
    @State private var localReaderRoute: LocalReaderRoute?
    @State private var linkToOpen: ChatWebLink?
    @State private var forwardedSelection: ForwardedSelection?
    @State private var linkNotice: String?
    @State private var localLinkCopyFailed = false
    @State private var stickerPreview: StickerSelection?
    @State private var quoteMediaPreview: QuotedMediaSelection?
    @State private var stickerError = false
    @State private var recordingVoice = false
    @State private var playingVoice: VoiceSelection?
    @State private var voiceStatus: String?
    @State private var voiceSendTask: Task<Void, Never>?
    @State private var chooseVideo = false
    @State private var pickVideoOriginal = false
    @State private var selectedVideos: [PhotosPickerItem] = []
    @State private var videoImportRequest: UUID?
    @State private var importingVideo = false
    @State private var videoError: String?
    @State private var chooseFile = false
    @State private var showAttachmentPaste = false
    @State private var attachmentDropTarget = false
    @State private var fileImportMode: ConversationFileImport.Mode = .automatic
    @State private var filePreview: FileSelection?
    @State private var importingFile = false
    @State private var fileRequest = UUID()
    @State private var fileTask: Task<Void, Never>?
    @State private var fileError: String?
    @FocusState private var composerFocused: Bool

    private struct TimelineJump: Identifiable {
        enum Placement { case top, center, latest }
        let id = UUID()
        let key: MessageKey
        let placement: Placement
        let animated: Bool
    }

    private enum TimelineMarker: Hashable { case latest }


    private struct RecallPrompt {
        let visibleKey: MessageKey
        let target: RecallTarget
    }

    private enum LocalReaderRoute: Hashable, Identifiable {
        case history
        case reply(MessageKey)
        var id: Self { self }
        var focus: MessageKey? {
            if case .reply(let key) = self { return key }
            return nil
        }
    }

    private enum PendingSend {
        case compose(String, MessageKey?, [String], everyone: Bool, reply: LocalReplyDraft?)
        case queued(MessageKey)
    }

    private func mentionsEveryone(_ intent: PendingSend) -> Bool {
        switch intent {
        case .compose(_, _, _, let everyone, _): return everyone
        case .queued(let key): return store.queuedMentionsEveryone(key)
        }
    }
    private func submitReadSync(_ boundary: ConversationReadBoundary) {
        guard !syncingRead, scenePhase == .active, canSend, let native, boundary.thread == chat.id else { return }
        syncingRead = true
        Task { @MainActor in
            defer { syncingRead = false }
            guard canSend, scenePhase == .active else { return }
            let status = await store.syncConversationRead(boundary, confirmedThread: chat.id, using: native)
            guard canView, scenePhase == .active else { return }
            readFeedback = status.message
            showReadFeedback = true
        }
    }

    private var canView: Bool { native.map { $0.phase == .connected && $0.inbox === store } ?? true }
    private var canSend: Bool { canView && store.canMessageIdentity(chat.id) }
    private var canSendAssistantDraft: Bool {
        assistantDraft.map { $0.permitsQuote(quoting, in: store, thread: chat.id) } ?? true
    }

    private func updateNotificationReader() {
        guard isReadingForNotification, scenePhase == .active, let native,
              native.phase == .connected, native.inbox === store else {
            store.removeNotificationReader(notificationReader)
            return
        }
        store.observeNotificationReader(notificationReader, thread: chat.id)
    }

    private func fillLocalReply(_ suggestion: LocalReplyDraft) -> Bool {
        let hasContext = quoting != nil || !mentioning.isEmpty || mentioningEveryone ||
            confirmEveryoneSend || store.attachmentDraft(in: chat.id) != nil
        guard let route = localReaderRoute, canSend, scenePhase == .active,
              route.focus.map({ $0 == suggestion.source }) ?? true,
              suggestion.canFill(draft, hasContext: hasContext, in: store, thread: chat.id) else { return false }
        assistantDraft = suggestion
        draft = suggestion.body
        quoting = suggestion.quote?.key
        localReaderRoute = nil
        return true
    }

    private func openLocalReply(_ key: MessageKey) {
        guard localReaderRoute == nil, canSend, scenePhase == .active, !confirmEveryoneSend,
              localReplyModelAvailable(), let row = store.localReadMessage(key, thread: chat.id),
              LocalConversationReader.replyable(row) else { return }
        composerFocused = false
        localReaderRoute = .reply(key)
    }

    private var composerDraftInput: ConversationComposerDraft {
        .init(text: draft, quote: quoting, mentions: mentioning, mentionEveryone: mentioningEveryone)
    }

    private func restoreComposerDraft() {
        let saved = store.savedComposerDraft(in: chat.id)
        composerDraftRevision = saved?.revision
        draft = saved?.input.text ?? ""
        quoting = saved?.input.quote
        mentioning = saved?.input.mentions ?? []
        mentioningEveryone = saved?.input.mentionEveryone ?? false
        assistantDraft = nil
        composerDraftConflict = false
        composerDraftNotSaved = false
        restoredComposerDraft = true
    }

    private func saveComposerDraft() {
        // An assistant draft carries live source/provenance. It must never
        // come back as an ordinary editor after that authorization ends.
        guard restoredComposerDraft, assistantDraft == nil else { return }
        switch store.writeComposerDraft(composerDraftInput, in: chat.id, expectedRevision: composerDraftRevision) {
        case .saved(let record):
            composerDraftRevision = record?.revision
            composerDraftConflict = false
            composerDraftNotSaved = false
        case .stale:
            composerDraftConflict = true
            composerDraftNotSaved = false
        case .unavailable:
            composerDraftNotSaved = true
        }
    }

    private func openGallery(_ key: MessageKey) {
        guard canView, scenePhase == .active,
              let entry = store.conversationGalleryEntry(for: key, in: chat.id, allowChannels: native != nil)
        else { return }
        composerFocused = false
        galleryEntry = entry
    }

    private func copyLocalChatLink(_ kind: LocalChatDestination.Kind, key message: MessageKey? = nil) {
        guard canView, scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              let native, message == nil || message?.threadID == chat.id else { return }
        let destination = LocalChatDestination(account: native.account, thread: chat.id, kind: kind,
                                               messageID: message?.serverOrLocalID)
        guard destination.resolve(in: store) != nil,
              let key = LocalChatLinkKey.get(creating: true), let link = LocalChatLink.seal(destination, key: key) else {
            localLinkCopyFailed = true
            return
        }
        ChatClipboard.copy(link.url.absoluteString)
        UIAccessibility.post(notification: .announcement, argument: "已复制本机链接")
    }

    private var messages: [ChatMessage] { store.history(chat.id) }
    private var readingSearchTarget: Bool { initialSearchTarget != nil && !dismissedSearchTarget }

    private func positionTimeline(at key: MessageKey, in rows: [ChatMessage],
                                  placement: TimelineJump.Placement, animated: Bool) {
        guard key.threadID == chat.id else { return }
        timeline.include(key, in: rows)
        timelineEdge.holdForJump()
        timelineJump = .init(key: key, placement: placement, animated: animated)
    }

    private func returnToLatest(_ rows: [ChatMessage], endingSearch: Bool) {
        if endingSearch {
            dismissedSearchTarget = true
            store.markRead(chat.id)
        }
        highlightedOrigin = nil
        if let key = rows.last?.key {
            positionTimeline(at: key, in: rows, placement: .latest, animated: true)
        }
    }

    private func saveReadingPosition() {
        guard timeline.initialized, !readingSearchTarget, timelineJump == nil else { return }
        if timelineEdge.nearLatest {
            store.rememberConversationReadingAnchor(nil, in: chat.id)
        } else if let firstVisibleMessage {
            store.rememberConversationReadingAnchor(firstVisibleMessage, in: chat.id)
        }
    }

    private func searchPositionNotice(found: Bool, newest: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Label(found ? String(localized: "搜索定位") : String(localized: "原消息已撤回或不在本机"),
                  systemImage: found ? "scope" : "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(found ? Color.teal : Color.secondary)
            Spacer(minLength: 2)
            Button(action: newest) {
                Label(String(localized: "回到最新"), systemImage: "arrow.down")
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.teal)
        }
        .padding(.horizontal, 14)
        .background(.regularMaterial)
    }

    var body: some View {
        Group {
            if canView {
                conversation
            } else {
                ContentUnavailableView(String(localized: "账户已断开"), systemImage: "lock", description: Text(String(localized: "重新连接后可查看会话。")))
                    .navigationTitle(String(localized: "会话"))
            }
        }
    }

    private var conversation: some View {
        let history = messages
        let importing = openingPhoto
        let searchAnchor = readingSearchTarget ? initialSearchTarget.flatMap {
            store.searchAnchor($0, in: chat.id, history: history)
        } : nil
        let timelineStart = timeline.start(in: history)
        let latest = history.last?.key
        let timelineView = ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    let accountLabel = native == nil ? String(localized: "离线演示 · 内容仅保存在本机")
                        : canView ? String(localized: "授权账户 · 已连接") : String(localized: "授权账户 · 已断开")
                    Label(accountLabel, systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if chat.isFileTransfer, history.isEmpty {
                        ContentUnavailableView(String(localized: "在设备之间传文件"), systemImage: chat.symbol,
                                               description: Text(String(localized: "发送给当前微信账号的文件传输助手。用回形针选取文件，发送前可以核对。")))
                    }
                    if timelineStart > 0 {
                        Button {
                            guard canView, scenePhase == .active, timelineJump == nil,
                                  let previousFirst = timeline.revealOlder(in: history) else { return }
                            positionTimeline(at: previousFirst, in: history, placement: .top, animated: false)
                        } label: {
                            Label(String(localized: "查看更早的本机消息"), systemImage: "clock.arrow.circlepath")
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                    }
                    ForEach(Array(history.enumerated().dropFirst(timelineStart)), id: \.element.id) { index, message in
                        if index == 0 || !Calendar.current.isDate(message.date, inSameDayAs: history[index - 1].date) {
                            Text(message.date, format: .dateTime.month().day().weekday())
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.secondary.opacity(0.10), in: Capsule())
                        }
                        Group {
                            if message.isSystemNotice {
                                systemNoticeRow(message, highlighted: searchAnchor == message.key || highlightedOrigin == message.id)
                            } else {
                                conversationBubble(message, history: history, searchAnchor: searchAnchor)
                            }
                        }
                        .modifier(VisibleHistoryMedia(row: message, store: store, workspace: native,
                                                       enabled: canView && isReadingForNotification && scenePhase == .active))
                        .id(message.key)
                        .onAppear {
                            if searchAnchor == message.key, alignedSearchTarget != message.key {
                                alignedSearchTarget = message.key
                                // Center again once this lazy row has its measured height.
                                Task { @MainActor in
                                    await Task.yield()
                                    if canView, readingSearchTarget,
                                       store.searchAnchor(message.key, in: chat.id, history: messages) != nil {
                                        proxy.scrollTo(message.key, anchor: .center)
                                    }
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(message.isSystemNotice ? String(localized: "系统提示") : (message.outgoing ? "我" : chat.title))
                    }
                    Color.clear.frame(height: 1).id(TimelineMarker.latest).accessibilityHidden(true)
                }
                .scrollTargetLayout()
                .padding()
                .onGeometryChange(for: ConversationTimelineEdge.Sample?.self) { geometry in
                    guard let viewport = geometry.bounds(of: .scrollView(axis: .vertical)), viewport.height > 0 else { return nil }
                    let frame = geometry.frame(in: .scrollView(axis: .vertical))
                    return .init(latest: latest, near: frame.maxY <= viewport.height + 52)
                } action: { sample in
                    if let sample { timelineEdge.record(sample) }
                }
            }
            .background(AppPalette.chatCanvas)
            .scrollPosition(id: $firstVisibleMessage, anchor: .top)
            .defaultScrollAnchor(timeline.initialized || readingSearchTarget ? nil : .bottom)
            .scrollDismissesKeyboard(.interactively)
            .task(id: history.isEmpty) {
                guard !Task.isCancelled, canView, !timeline.initialized, !history.isEmpty else { return }
                let saved = readingSearchTarget ? nil : store.conversationReadingAnchor(in: chat.id, history: history)
                timeline.open(history, focus: searchAnchor ?? saved)
                if let searchAnchor {
                    positionTimeline(at: searchAnchor, in: history, placement: .center, animated: false)
                } else if let saved {
                    positionTimeline(at: saved, in: history, placement: .top, animated: false)
                } else if !readingSearchTarget, let latest {
                    positionTimeline(at: latest, in: history, placement: .latest, animated: false)
                }
            }
            .onChange(of: searchAnchor) { _, key in
                guard timeline.initialized, readingSearchTarget, let key else { return }
                positionTimeline(at: key, in: history, placement: .center, animated: false)
            }
            .task(id: timelineJump?.id) {
                guard let request = timelineJump else { return }
                await Task.yield()
                guard !Task.isCancelled, timelineJump?.id == request.id else { return }
                defer { timelineJump = nil; timelineEdge.finishedJump() }
                let rows = messages
                guard canView, request.key.threadID == chat.id else { return }
                let scroll = {
                    switch request.placement {
                    case .latest:
                        if !rows.isEmpty { proxy.scrollTo(TimelineMarker.latest, anchor: .bottom) }
                    case .top:
                        if rows.contains(where: { $0.key == request.key }) { proxy.scrollTo(request.key, anchor: .top) }
                    case .center:
                        if store.searchAnchor(request.key, in: chat.id, history: rows) != nil {
                            proxy.scrollTo(request.key, anchor: .center)
                        }
                    }
                }
                if request.animated && !reduceMotion { withAnimation(.easeOut(duration: 0.22), scroll) }
                else { scroll() }
            }
            .onChange(of: latest) { previous, key in
                guard timeline.initialized, !readingSearchTarget, timelineJump == nil, let key,
                      timelineEdge.shouldFollow(from: previous) else { return }
                positionTimeline(at: key, in: history, placement: .latest, animated: true)
            }
            .overlay(alignment: .bottomTrailing) {
                if timeline.initialized && !readingSearchTarget && !timelineEdge.nearLatest,
                   timelineJump == nil, latest != nil {
                    Button {
                        returnToLatest(history, endingSearch: false)
                    } label: {
                        Label(String(localized: "回到最新"), systemImage: "arrow.down")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 13)
                            .frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.teal)
                    .padding(.trailing, 14)
                    .padding(.bottom, 6)
                }
            }
            .sheet(isPresented: Binding(get: { galleryEntry != nil }, set: { if !$0 { galleryEntry = nil } }),
                   onDismiss: {
                let origin = galleryOrigin
                galleryOrigin = nil
                guard let origin, canView, scenePhase == .active,
                      store.conversationGalleryEntry(for: origin, in: chat.id, allowChannels: native != nil) != nil
                else { return }
                highlightedOrigin = origin.serverOrLocalID
                positionTimeline(at: origin, in: messages, placement: .center, animated: true)
            }) {
                ConversationMediaGallery(chat: chat, store: store, workspace: native, entry: $galleryEntry) { key in
                    galleryOrigin = key
                    galleryEntry = nil
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if readingSearchTarget {
                    VStack(spacing: 0) {
                        if localLinkKind == .media, let key = searchAnchor,
                           store.conversationGalleryEntry(for: key, in: chat.id, allowChannels: native != nil) != nil {
                            Button { openGallery(key) } label: {
                                Label("查看链接中的媒体", systemImage: "photo.on.rectangle")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(.regularMaterial)
                        }
                        searchPositionNotice(found: searchAnchor != nil) {
                            returnToLatest(messages, endingSearch: true)
                        }
                    }
                }
            }
        }
        .onAppear {
            if !restoredComposerDraft { restoreComposerDraft() }
            isReadingForNotification = true
            updateNotificationReader()
            if initialSearchTarget == nil && localLinkKind == nil { store.markRead(chat.id) }
        }
        .task(id: composerDraftInput) {
            guard scenePhase == .active, canSend, restoredComposerDraft, assistantDraft == nil else { return }
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard !Task.isCancelled, scenePhase == .active, canSend, isReadingForNotification else { return }
            saveComposerDraft()
        }
        .onDisappear {
            saveComposerDraft()
            saveReadingPosition()
            isReadingForNotification = false
            store.removeNotificationReader(notificationReader)
        }
        .onChange(of: scenePhase) {
            updateNotificationReader()
            if scenePhase != .active {
                if isReadingForNotification { saveComposerDraft() }
                saveReadingPosition()
                pending = nil
                confirmEveryoneSend = false
                queuedCancellationError = nil
            }
        }
        .navigationTitle(store.currentTitle(chat))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let native, native.voiceDialSelection(for: chat, in: store) != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    VoiceDialButton(workspace: native, store: store, chat: chat, iconOnly: true)
                }
            }
            if let native, native.canStartGroupVoice(chat, in: store) {
                ToolbarItem(placement: .topBarTrailing) {
                    GroupVoiceDialButton(workspace: native, store: store, chat: chat)
                }
            }
            if let native, canView, chat.group, GroupCreationDraft.validRoom(chat.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        DirectoryDetail(chat: chat, store: store, workspace: native)
                    } label: { Label(String(localized: "群聊详情"), systemImage: "person.2") }
                }
            }
            if let native, canSend, !chat.group, !chat.isFileTransfer, ThreadPreferences.validThread(chat.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        ThreadPreferencesPanel(chat: chat, store: store, workspace: native)
                    } label: { Label(String(localized: "聊天设置"), systemImage: "ellipsis.circle") }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let native, !canSend, !chat.group, !chat.isFileTransfer {
                    NavigationLink {
                        ContactRemovalPanel(chat: chat, store: store, workspace: native)
                    } label: {
                        Label("核对好友状态", systemImage: "person.crop.circle.badge.questionmark")
                    }
                } else {
                Menu {
                    if store.canReadLocalThread(chat.id) {
                        NavigationLink {
                            ConversationMediaShelf(chat: chat, store: store, workspace: native) { thread, key in
                                Conversation(chat: thread, store: store, native: native, initialSearchTarget: key)
                            }
                        } label: {
                            Label(String(localized: "聊天文件与媒体"), systemImage: "photo.on.rectangle")
                        }
                        if native != nil {
                            Button { copyLocalChatLink(.conversation) } label: {
                                Label("复制本机会话链接", systemImage: "link")
                            }
                        }
                        if let native {
                            NavigationLink {
                                ChatMirrorComparisonPanel(chat: chat, store: store, workspace: native) { key in
                                    Conversation(chat: chat, store: store, native: native, initialSearchTarget: key)
                                }
                            } label: {
                                Label("对比镜像副本", systemImage: "square.split.2x1")
                            }
                            NavigationLink {
                                ChatMirrorExportPanel(chat: chat, store: store, workspace: native)
                            } label: {
                                Label("导出会话镜像", systemImage: "doc.badge.arrow.up")
                            }
                        }
                    }
                    Button {
                        composerFocused = false
                        localReaderRoute = .history
                    } label: { Label(String(localized: "本机会话检索"), systemImage: "text.magnifyingglass") }
                    if native != nil, canSend, let boundary = store.conversationReadBoundary(chat.id) {
                        if let prior = store.lastConversationRead(chat.id), prior.boundary.throughTime >= boundary.throughTime,
                           prior.status != .notSubmitted {
                            Button {
                                readFeedback = prior.status.message
                                showReadFeedback = true
                            } label: { Label("查看已读同步结果", systemImage: "info.circle") }
                            .disabled(syncingRead)
                        } else {
                            Button {
                                composerFocused = false
                                readBoundary = boundary
                                confirmReadSync = true
                            } label: {
                                Label(syncingRead ? "正在同步已读…" : "同步已读到微信", systemImage: "checkmark.bubble")
                            }
                            .disabled(syncingRead)
                        }
                    }
                    Button {
                        composerFocused = false
                        shareLink = true
                    } label: { Label("分享链接", systemImage: "link") }
                    Button {
                        composerFocused = false
                        chooseSticker = true
                    } label: { Label(String(localized: "表情"), systemImage: "face.smiling") }
                    Button {
                        composerFocused = false
                        recordingVoice = true
                    } label: { Label("语音消息", systemImage: "mic") }
                    .disabled(native?.voiceDisplay != nil || voiceSendTask != nil || store.voiceSendProgress != nil)
                    Button {
                        composerFocused = false
                        pickVideoOriginal = false
                        chooseVideo = true
                    } label: { Label("添加压缩视频", systemImage: "video") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    if native != nil {
                        Button {
                            composerFocused = false
                            chooseOriginalPhoto = true
                        } label: { Label("添加原图", systemImage: "photo.on.rectangle") }
                        .disabled(openingPhoto || store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                        Button {
                            composerFocused = false
                            pickVideoOriginal = true
                            chooseVideo = true
                        } label: { Label("添加原视频", systemImage: "film") }
                        .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    }
                    Button {
                        composerFocused = false
                        fileImportMode = .automatic
                        chooseFile = true
                    } label: { Label("从「文件」选取附件", systemImage: "doc.on.doc") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    if native != nil {
                        Button {
                            composerFocused = false
                            fileImportMode = .originalMedia
                            chooseFile = true
                        } label: { Label("从「文件」添加原图与原视频", systemImage: "photo.on.rectangle.angled") }
                        .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    }
                    Button {
                        composerFocused = false
                        fileImportMode = .originalFiles
                        chooseFile = true
                    } label: { Label("从「文件」按原文件添加", systemImage: "doc") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    Button {
                        composerFocused = false
                        showAttachmentPaste = true
                    } label: { Label("粘贴附件", systemImage: "document.on.clipboard") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                } label: {
                    if importingFile || importingVideo { ProgressView() }
                    else { Image(systemName: "paperclip").font(.body.weight(.medium)) }
                }
                .disabled(importingFile || importingVideo || !canSend)
                .accessibilityLabel(native == nil ? "添加附件" : "会话与附件操作")
                }
            }
        }
        .alert("同步已读到微信？", isPresented: $confirmReadSync, presenting: readBoundary) { boundary in
            Button("同步此会话") { submitReadSync(boundary) }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { boundary in
            Text(String(localized: "thread.read.scope", defaultValue: "将「\(store.currentTitle(chat))」同步为已读，截至 \(Date(timeIntervalSince1970: TimeInterval(boundary.throughTime)).formatted(date: .abbreviated, time: .shortened))。不会同步其他会话。"))
        }
        .alert("已读同步", isPresented: $showReadFeedback) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text(readFeedback ?? "")
        }
        .alert("未能复制本机链接", isPresented: $localLinkCopyFailed) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text("请确认设备已解锁、账号已连接，并且原消息仍然可用。")
        }
        .alert(String(localized: "重新载入本机草稿？"), isPresented: $confirmReloadComposer) {
            Button(String(localized: "载入"), role: .destructive) {
                guard canSend, scenePhase == .active else { return }
                restoreComposerDraft()
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text(String(localized: "将替换此编辑框中尚未保存的内容，不会发送消息。"))
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { confirmReadSync = false; readBoundary = nil }
        }
        let composerView = timelineView.safeAreaInset(edge: .bottom) {
            if canSend {
            VStack(alignment: .leading, spacing: 3) {
                if let draft = store.attachmentDraft(in: chat.id) {
                    Button {
                        openAttachmentReview(draft)
                    } label: {
                        HStack(spacing: 9) {
                            Label(String(localized: "media.attachment.draft", defaultValue: "附件草稿 · \(draft.items.count) 项"), systemImage: "paperclip")
                            Spacer(minLength: 5)
                            Text("编辑").fontWeight(.semibold)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .font(.footnote)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let progress = store.attachmentBatchProgress, progress.recipient == chat.id {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.confirmed), total: Double(progress.total)) {
                            Text(String(localized: "media.attachment.progress", defaultValue: "发送已确认 \(progress.confirmed)/\(progress.total) 项")).font(.footnote)
                        }
                        Button("停止后续") { attachmentSendTask?.cancel() }
                            .font(.footnote).frame(minHeight: 44)
                            .disabled(attachmentSendTask == nil)
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let progress = store.voiceSendProgress, progress.recipient == chat.id, progress.total > 1 {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.confirmed), total: Double(progress.total)) {
                            Text(String(localized: "media.voice.progress", defaultValue: "语音已确认 \(progress.confirmed)/\(progress.total) 段")).font(.footnote)
                        }
                        Button("停止后续") { voiceSendTask?.cancel() }
                            .font(.footnote).frame(minHeight: 44)
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let native, let progress = native.diskFileProgress, progress.recipient == chat.id {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            if progress.isDeterminate {
                                ProgressView(value: Double(progress.bytes), total: Double(progress.total)) {
                                    Text(progress.title).font(.footnote)
                                }
                            } else {
                                ProgressView { Text(progress.title).font(.footnote) }
                            }
                        }
                        if progress.stage < 5 {
                            Button(String(localized: "取消")) { native.cancelDiskFileSend(in: chat.id) }
                                .font(.footnote)
                                .frame(minHeight: 44)
                        }
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let quoting {
                    HStack(spacing: 8) {
                        Image(systemName: "quote.bubble").foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(verbatim: WeChatEmojiDisplay.bundled.render(store.quoteOriginal(quoting)?.body ?? String(localized: "原消息已不可引用")))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button {
                            self.quoting = nil
                            assistantDraft = assistantDraft?.removingQuote()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(String(localized: "移除引用"))
                    }
                    .padding(.leading, 12)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                if mentioningEveryone {
                    Button { mentioningEveryone = false } label: {
                        Label("@所有人", systemImage: "xmark.circle")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 10).frame(minHeight: 44)
                            .background(.orange.opacity(0.15), in: Capsule())
                    }
                    .accessibilityHint(String(localized: "移除全体提醒"))
                } else if !mentioning.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(mentioning, id: \.self) { id in
                                let member = store.mentionChoices(chat.id).first { $0.id == id }
                                Button { mentioning.removeAll { $0 == id } } label: {
                                    Label("@" + (member?.displayName ?? id), systemImage: "xmark.circle")
                                        .font(.footnote)
                                        .padding(.horizontal, 8)
                                        .frame(minHeight: 44)
                                        .background(.teal.opacity(0.12), in: Capsule())
                                }
                                .accessibilityHint(String(localized: "移除此提及"))
                            }
                        }
                    }
                }
                if composerDraftConflict {
                    HStack {
                        Text(String(localized: "此会话的本机草稿已在别处更新。"))
                        Spacer(minLength: 4)
                        Button(String(localized: "重新载入")) { confirmReloadComposer = true }
                            .frame(minHeight: 44)
                    }
                    .font(.footnote)
                } else if composerDraftNotSaved {
                    Label(String(localized: "草稿未能保存；关闭前可复制当前文字。"), systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if assistantDraft != nil {
                    HStack {
                        Label(canSendAssistantDraft ? String(localized: "本机起草 · 发送前请核对") : String(localized: "原消息已失效，不能发送这份草稿"),
                              systemImage: canSendAssistantDraft ? "pencil" : "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(canSendAssistantDraft ? Color.secondary : Color.orange)
                        Spacer(minLength: 4)
                        Button(String(localized: "清除")) {
                            if assistantDraft?.quote != nil { quoting = nil }
                            assistantDraft = nil
                            draft = ""
                        }
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                        .accessibilityLabel(String(localized: "清除本机回复草稿"))
                    }
                }
                composerInput(importing: importing)
            }
            .padding(.horizontal)
            .padding(.vertical, 7)
            .background(.thinMaterial)
            .overlay(alignment: .top) {
                if attachmentDropTarget {
                    Label("松开以添加到附件草稿", systemImage: "paperclip")
                        .font(.footnote.weight(.medium))
                        .padding(9)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onDrop(of: ProviderAttachmentBatch.contentTypes, isTargeted: $attachmentDropTarget, perform: importProviders)
            } else {
                Label(chat.group
                      ? (store.isGroupDeparted(chat.id) ? "已退出群聊，仍可查看本机聊天记录" : "退出结果待核对，暂不发送新消息")
                      : (store.isContactRemoved(chat.id) ? "已移出通讯录，仍可查看聊天记录" : "删除结果待确认，暂不发送新消息"),
                      systemImage: "text.bubble")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal)
                    .background(.thinMaterial)
            }
        }
        .task(id: selectedPhotos) { await preparePhotos(selectedPhotos, original: false) }
        .photosPicker(isPresented: $chooseOriginalPhoto, selection: $selectedOriginalPhotos,
                      maxSelectionCount: ReviewedPictureBatch.limit, selectionBehavior: .ordered,
                      matching: .images, preferredItemEncoding: .current)
        .task(id: selectedOriginalPhotos) { await preparePhotos(selectedOriginalPhotos, original: true) }
        .photosPicker(isPresented: $chooseVideo, selection: $selectedVideos,
                      maxSelectionCount: ReviewedVideoBatch.limit, selectionBehavior: .ordered,
                      matching: .videos, preferredItemEncoding: .current)
        .task(id: selectedVideos) { await prepareVideos(selectedVideos, original: pickVideoOriginal) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                pendingRecall = nil
                confirmRecall = false
                selectedPhotos = []
                selectedOriginalPhotos = []
                chooseOriginalPhoto = false
                showAttachmentPaste = false
                attachmentDropTarget = false
                attachmentReview = nil
                reviewedComposerText = nil
                attachmentSendTask?.cancel()
                photoImportID = nil
                openingPhoto = false
                clearFileSelection()
                selectedVideos = []
                chooseVideo = false
                videoImportRequest = nil
                importingVideo = false
                chooseSticker = false
                shareLink = false
                localReaderRoute = nil
                linkToOpen = nil
                forwardedSelection = nil
                stickerPreview = nil
                recordingVoice = false
                voiceSendTask?.cancel()
                playingVoice = nil
                galleryEntry = nil
                galleryOrigin = nil
                confirmReloadComposer = false
            }
        }
        .onDisappear {
            fileTask?.cancel(); attachmentSendTask?.cancel(); voiceSendTask?.cancel()
        }
        .fileImporter(isPresented: $chooseFile, allowedContentTypes: [.data], allowsMultipleSelection: true) { selection in
            switch selection {
            case .success(let urls): readFiles(urls, mode: fileImportMode)
            case .failure: fileError = String(localized: "无法从「文件」读取附件。")
            }
        }
        .sheet(isPresented: $showAttachmentPaste) {
            VStack(alignment: .center, spacing: 14) {
                Text("粘贴附件").font(.headline)
                Text(String(localized: "media.attachment.paste", defaultValue: "将支持的图片、视频或文件加入「\(store.currentTitle(chat))」的草稿，不会发送。"))
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                PasteButton(supportedContentTypes: ProviderAttachmentBatch.contentTypes) { providers in
                    showAttachmentPaste = false
                    _ = importProviders(providers)
                }
                .controlSize(.large)
                .disabled(!canSend)
                Button(String(localized: "取消")) { showAttachmentPaste = false }
            }
            .padding(24)
            .presentationDetents([.medium])
        }
        .sheet(item: $forwardedSelection) { entry in
            ForwardedPanel(key: entry.id, store: store, workspace: native)
        }
        .sheet(item: $localReaderRoute) { route in
            NavigationStack {
                LocalConversationReaderPanel(title: store.currentTitle(chat), makeReader: {
                    if let native { return native.localReader(for: chat.id, in: store) }
                    return LocalConversationReader(store: store, thread: chat.id) { true }
                }, focusedReply: route.focus, fillComposer: fillLocalReply) { key in
                    Conversation(chat: chat, store: store, native: native, initialSearchTarget: key)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "关闭")) { localReaderRoute = nil }
                    }
                }
            }
        }
        .sheet(isPresented: $shareLink) {
            LinkComposePanel(recipient: store.currentTitle(chat), simulated: native == nil) { card in
                guard shareLink, canSend, scenePhase == .active else { return }
                shareLink = false
                Task {
                    guard canSend, scenePhase == .active else { return }
                    let driver: any LinkSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    if !(await store.sendLink(card, to: chat.id, confirmedRecipient: chat.id, using: driver)) {
                        linkNotice = String(localized: "无法保存链接卡片的发送状态。请先检查会话，避免重复发送。")
                    }
                }
            }
        }
        .sheet(item: $linkToOpen) { selection in
            if canView, store.isCurrentWebLink(selection) {
                LinkOpenPanel(link: selection) {
                    guard linkToOpen == selection, canView, scenePhase == .active,
                          selection.id.threadID == chat.id, store.isCurrentWebLink(selection) else {
                        linkToOpen = nil
                        linkNotice = String(localized: "此链接已不可打开。")
                        return
                    }
                    linkToOpen = nil
                    openURL(selection.address) { accepted in
                        if !accepted { linkNotice = String(localized: "系统无法打开此地址。") }
                    }
                }
            } else {
                ContentUnavailableView("此链接已不可打开", systemImage: "lock")
            }
        }
        .sheet(isPresented: $chooseSticker) {
            StickerComposePanel(recipient: store.currentTitle(chat), simulated: native == nil, workspace: native) { sticker in
                guard chooseSticker, canSend else { return }
                chooseSticker = false
                Task {
                    let driver: any StickerSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    if !(await store.sendSticker(sticker, to: chat.id, confirmedRecipient: chat.id, using: driver)) {
                        stickerError = true
                    }
                }
            }
        }
        .sheet(item: $stickerPreview) { selection in
            StickerPreviewPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(item: $quoteMediaPreview) { selection in
            if let native, canView, selection.key.threadID == chat.id {
                if selection.image {
                    PicturePreviewPanel(key: selection.key, store: store, workspace: native, quoted: true,
                                        permits: { canView && selection.key.threadID == chat.id })
                } else {
                    StickerPreviewPanel(key: selection.key, store: store, workspace: native,
                                        allowsLibraryChanges: false, quoted: true,
                                        permits: { canView && selection.key.threadID == chat.id })
                }
            } else {
                ContentUnavailableView("引用媒体已不可查看", systemImage: "lock")
            }
        }
        .sheet(isPresented: $recordingVoice) {
            VoiceComposePanel(recipient: store.currentTitle(chat), simulated: native == nil) { recording in
                guard recordingVoice, canSend, scenePhase == .active, voiceSendTask == nil else { return }
                recordingVoice = false
                voiceSendTask = Task {
                    defer { voiceSendTask = nil }
                    let driver: any VoiceSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    let result = await store.sendVoiceRecording(recording, to: chat.id,
                                                                confirmedRecipient: chat.id, using: driver)
                    switch result {
                    case .complete: break
                    case .notStarted:
                        voiceStatus = "这次录音没有开始发送，请检查会话或连接状态。"
                    case .stopped(let confirmed, let total, let uncertain):
                        let summary = "已确认 \(confirmed)/\(total) 段。"
                        voiceStatus = summary + (uncertain
                            ? "有一段结果待确认，后续已停止。请先检查会话，不要重发整段录音。"
                            : "发送已停止，未处理的语音段不会自动重发。")
                    }
                }
            }
        }
        .sheet(item: $playingVoice) { selection in
            VoicePlaybackPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(item: $attachmentReview, onDismiss: { reviewedComposerText = nil }) { media in
            let text = reviewedComposerText
            let quotePreview = text?.quote.flatMap { store.quoteOriginal($0)?.body }
            ConversationAttachmentReview(draft: media, recipient: store.currentTitle(chat), simulated: native == nil,
                                         text: text, quotePreview: quotePreview,
                                         textPermitted: text.map(permitsCombinedText) ?? false) { order in
                guard scenePhase == .active, canSend, attachmentReview?.id == media.id else { return }
                if !store.editAttachmentDraft(in: chat.id, revision: media.id, order: order) {
                    attachmentError = String(localized: "附件已更新，请重新核对。")
                }
                attachmentReview = nil
            } submit: { order, includeText in
                guard attachmentReview?.id == media.id, !includeText || text != nil else { return }
                beginAttachmentSend(media, order: order, text: includeText ? text : nil)
            }
        }
        .sheet(item: $filePreview) { selection in
            FileDownloadPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(isPresented: $chooseMembers) {
            MemberPicker(chat: chat, store: store, workspace: native, chosen: $mentioning, everyone: $mentioningEveryone)
        }
        return conversationDialogs(for: composerView)
    }

    private func composerInput(importing: Bool) -> some View {
        MessageComposerLayout(prefersStacked: typeSize.isAccessibilitySize) {
            HStack(spacing: 5) {
                PhotosPicker(selection: $selectedPhotos, maxSelectionCount: ReviewedPictureBatch.limit,
                             selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current) {
                    Group {
                        if importing { ProgressView() }
                        else { Image(systemName: "photo").font(.title3.weight(.semibold)) }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(openingPhoto || !canSend || store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                .accessibilityLabel(String(localized: "chat.composer.photos", defaultValue: "从相册选图，最多 \(ReviewedPictureBatch.limit) 张"))
                if chat.id.hasSuffix("@chatroom") {
                    Button { chooseMembers = true } label: {
                        Image(systemName: "at").font(.title3.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(String(localized: "提及群成员"))
                    .disabled(!canSend)
                }
            }
            composerEditor
            composerAction
        }
    }

    private var composerEditor: some View {
        TextField(native == nil ? String(localized: "输入演示消息") : String(localized: "输入消息"), text: $draft, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .lineLimit(typeSize.isAccessibilitySize ? 2...3 : 1...4)
            .frame(maxWidth: .infinity, minHeight: 44)
            .focused($composerFocused)
            .disabled(!restoredComposerDraft)
            .onChange(of: draft) {
                if draft.isEmpty, let prepared = assistantDraft {
                    if prepared.quote != nil { quoting = nil }
                    assistantDraft = nil
                }
            }
    }

    @ViewBuilder private var composerAction: some View {
        let attachments = store.attachmentDraft(in: chat.id)
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : composerDraftInput
        if attachments == nil, text == nil {
            Button {
                composerFocused = false
                recordingVoice = true
            } label: {
                Image(systemName: "mic.circle.fill")
                    .font(.system(size: 32))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(String(localized: "录制或导入语音消息"))
            .disabled(!canSend || native?.voiceDisplay != nil || voiceSendTask != nil || store.voiceSendProgress != nil)
        } else {
            Button {
                guard store.attachmentDraft(in: chat.id)?.id == attachments?.id else { return }
                if let attachments {
                    sendAttachmentsFromComposer(attachments, text: text)
                } else if let text {
                    prepare(.compose(text.text, text.quote, text.mentions, everyone: text.mentionEveryone, reply: assistantDraft))
                }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 32))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(attachments?.containsOriginalMedia == true ? String(localized: "核对附件") :
                                (native == nil ? String(localized: "提交本机演示消息") : String(localized: "发送消息")))
            .disabled(!canSend || (text.map { !permitsCombinedText($0) } ?? false) ||
                      (attachments != nil && (attachmentSendTask != nil || store.attachmentBatchProgress != nil ||
                                              openingPhoto || importingVideo || importingFile)))
        }
    }

    private func conversationDialogs<Content: View>(for content: Content) -> some View {
        content.alert(String(localized: "提醒群内所有人？"),
                            isPresented: $confirmEveryoneSend) {
            Button(String(localized: "发送并提醒所有人")) {
                let intent = pending
                pending = nil
                if let intent, mentionsEveryone(intent) { dispatch(intent) }
            }
            Button(String(localized: "取消"), role: .cancel) { pending = nil }
        } message: {
            Text(String(localized: "chat.send.everyone", defaultValue: "会在「\(store.currentTitle(chat))」提醒全体成员。发送前将重新核验你的群权限。"))
        }
        .alert(String(localized: "未取消发送"), isPresented: Binding(get: { queuedCancellationError != nil },
                                                 set: { if !$0 { queuedCancellationError = nil } })) {
            Button(String(localized: "好"), role: .cancel) { queuedCancellationError = nil }
        } message: {
            if let queuedCancellationError { Text(queuedCancellationError) }
        }
        .alert(String(localized: "撤回这条消息？"), isPresented: $confirmRecall) {
            Button(String(localized: "撤回消息"), role: .destructive) {
                if let prompt = pendingRecall, let native, canSend, !native.syncing, scenePhase == .active {
                    Task {
                        guard canSend, !native.syncing, scenePhase == .active else { return }
                        let result = await store.requestRecall(prompt.target, from: prompt.visibleKey,
                                                              confirmedThread: chat.id, using: native)
                        if result == .notSubmitted && store.displayRecall(prompt.target.key) == nil && canSend {
                            recallNotice = true
                        }
                    }
                } else { recallNotice = true }
                pendingRecall = nil
            }
            Button(String(localized: "取消"), role: .cancel) { pendingRecall = nil }
        } message: {
            Text(String(localized: "chat.recall.scope", defaultValue: "「\(store.currentTitle(chat))」中的消息将尝试撤回。如果超出微信允许的时间，可能无法撤回。"))
        }
        .alert("链接卡片", isPresented: Binding(get: { linkNotice != nil }, set: { if !$0 { linkNotice = nil } })) {
            Button(String(localized: "好"), role: .cancel) { linkNotice = nil }
        } message: {
            Text(linkNotice ?? "")
        }
        .alert(String(localized: "未能提交撤回"), isPresented: $recallNotice) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text(String(localized: "请刷新会话，确认所选消息仍可撤回。"))
        }
        .alert("无法保存表情发送状态", isPresented: $stickerError) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text("请先检查会话记录，不要重复发送。")
        }
        .alert("语音发送", isPresented: Binding(get: { voiceStatus != nil }, set: { if !$0 { voiceStatus = nil } })) {
            Button(String(localized: "好"), role: .cancel) { voiceStatus = nil }
        } message: {
            Text(voiceStatus ?? "")
        }
        .alert("附件草稿", isPresented: Binding(get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })) {
            Button(String(localized: "好"), role: .cancel) { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
        .alert("视频", isPresented: Binding(get: { videoError != nil }, set: { if !$0 { videoError = nil } })) {
            Button(String(localized: "好"), role: .cancel) { videoError = nil }
        } message: {
            Text(videoError ?? "")
        }
        .alert(String(localized: "文件"), isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button(String(localized: "好"), role: .cancel) { fileError = nil }
        } message: {
            Text(fileError ?? "")
        }
        .alert("图片", isPresented: Binding(get: { pictureError != nil }, set: { if !$0 { pictureError = nil } })) {
            Button(String(localized: "好"), role: .cancel) { pictureError = nil }
        } message: {
            Text(pictureError ?? "")
        }
        .alert(String(localized: "无法保存消息"), isPresented: $invalid) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text(String(localized: "请检查本机存储和引用状态，或缩短消息后重试。"))
        }
    }

    private func systemNoticeRow(_ message: ChatMessage, highlighted: Bool) -> some View {
        VStack(spacing: 5) {
            Text(verbatim: WeChatEmojiDisplay.bundled.render(message.body))
                .font(.footnote)
                .multilineTextAlignment(.center)
            Text(message.date, format: .dateTime.hour().minute())
                .font(.caption2.monospacedDigit())
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(highlighted ? Color.teal.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func messageActions(_ message: ChatMessage) -> some View {
        if store.copyableChatText(message) != nil {
            Button {
                guard scenePhase == .active, canView, message.threadID == chat.id,
                      let source = store.currentCopyableChatText(for: message.key) else { return }
                ChatClipboard.copy(source)
                UIAccessibility.post(notification: .announcement, argument: String(localized: "已复制原文"))
            } label: {
                Label(String(localized: "复制原文"), systemImage: "document.on.document")
            }
        }
        if canSend, LocalConversationReader.replyable(message),
           !store.isRecalled(message.serviceKey), localReplyModelAvailable() {
            Button {
                openLocalReply(message.key)
            } label: {
                Label(String(localized: "本机起草回复"), systemImage: "pencil.and.sparkles")
            }
        }
        if native != nil, canSend, store.isLocalReadRecord(message),
           TextDelivery.validServerID(message.id) {
            Button { copyLocalChatLink(.message, key: message.key) } label: {
                Label("复制本机消息链接", systemImage: "link")
            }
            if store.conversationGalleryEntry(for: message.key, in: chat.id, allowChannels: true) != nil {
                Button { copyLocalChatLink(.media, key: message.key) } label: {
                    Label("复制本机媒体链接", systemImage: "photo.on.rectangle")
                }
            }
        }
        if canSend, assistantDraft == nil, store.quoteOriginal(message.key) != nil {
            Button {
                quoting = message.key
                composerFocused = true
            } label: {
                Label(String(localized: "引用回复"), systemImage: "quote.bubble")
            }
        }
        if native != nil, canSend, let target = store.recallTarget(message.key) {
            Button(role: .destructive) {
                composerFocused = false
                pendingRecall = .init(visibleKey: message.key, target: target)
                confirmRecall = true
            } label: {
                Label(String(localized: "撤回消息"), systemImage: "arrow.uturn.backward")
            }
        }
    }

    private func conversationBubble(_ message: ChatMessage, history: [ChatMessage],
                                    searchAnchor: MessageKey?) -> some View {
        HStack {
            if message.outgoing { Spacer(minLength: 40) }
            VStack(alignment: message.outgoing ? .trailing : .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 7) {
                    if let preview = store.preview(for: message) {
                        QuotedContext(preview: preview) { id in
                            highlightedOrigin = id
                            let key = MessageKey(threadID: chat.id, serverOrLocalID: id)
                            if store.searchAnchor(key, in: chat.id, history: history) != nil {
                                positionTimeline(at: key, in: history, placement: .center, animated: true)
                            }
                        }
                    }
                    if native != nil, canView, let excerpt = store.quotedMedia(for: message.key) {
                        let image = excerpt.image != nil
                        Button {
                            guard scenePhase == .active, canView,
                                  store.quotedMedia(for: message.key) == excerpt else { return }
                            quoteMediaPreview = .init(key: message.key, image: image)
                        } label: {
                            Label(image ? "查看引用图片" : "查看引用表情",
                                  systemImage: image ? "photo" : "face.smiling")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    if canView, message.embeddedQuote?.link != nil, let link = store.quotedWebLink(for: message.key) {
                        Button { showWebLink(link) } label: {
                            Label("核对引用链接", systemImage: "link")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    if let member = store.verifiedSender(message) {
                        Text(member.displayName).font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if store.mentionsThisAccount(message) {
                        Label("提到了我", systemImage: "at")
                            .font(.caption.bold())
                            .foregroundStyle(.teal)
                    }
                    if message.isUnsupportedApplicationMessage {
                        Label(String(localized: "暂不支持的消息"), systemImage: "questionmark.bubble")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .padding(12)
                            .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
                    } else if let record = message.callHistory {
                        callHistoryBubble(record)
                    } else if let contact = message.attachedContact {
                        MessageCardTile(contact: contact)
                    } else if let pin = message.attachedLocation {
                        MessageCardTile(location: pin) {
                            scenePhase == .active && canView &&
                                store.staticLocation(for: message.key) == pin
                        }
                    } else if let record = message.attachedForward {
                        Button { forwardedSelection = .init(id: message.key) } label: {
                            ForwardedCardView(record: record)
                        }
                        .buttonStyle(.plain)
                    } else if let card = message.attachedLink {
                        if native != nil, canView, store.channelsCard(for: message.key) != nil {
                            Button {
                                openGallery(message.key)
                            } label: {
                                ChannelsLinkCardView(card: card, key: message.key, store: store, workspace: native, showAction: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("打开播放页面，不会自动下载")
                        } else if card.kind == .channels {
                            ChannelsLinkCardView(card: card, key: message.key, store: store, workspace: native)
                    } else if let link = store.webLink(in: message) {
                            Button {
                            showWebLink(link)
                            } label: {
                                LinkCardView(card: card, showAction: true)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("先查看实际地址，再选择是否打开")
                        } else {
                            LinkCardView(card: card)
                        }
                    } else if let sticker = message.attachedSticker {
                        if !message.isLocal, sticker.hasRenderableSource {
                            Button {
                                guard scenePhase == .active, canView, store.sticker(for: message.key) == sticker else { return }
                                stickerPreview = .init(key: message.key)
                            } label: {
                                InlineStickerBubble(key: message.key, sticker: sticker, store: store, workspace: native)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(String(localized: "轻点查看"))
                        } else {
                            let issue: StickerDownloadIssue = sticker.hasBlockedAddress == true ? .addressNotApproved : .noSource
                            VStack(alignment: .leading, spacing: 2) {
                                StickerCard(note: message.isLocal ? nil : issue.title)
                                if !message.isLocal, canView {
                                    DownloadLogButton(diagnostic: .init(.sticker, .prepare, .init(sticker: issue)))
                                }
                            }
                        }
                    } else if let voice = message.attachedVoice {
                        if !message.isLocal && voice.protectedPacket != nil {
                            Button { playingVoice = .init(key: message.key) } label: {
                                VoiceCard(voice: voice, note: native?.hasCachedVoice(message.key) == true
                                          ? String(localized: "已下载 · 轻点播放") : String(localized: "轻点播放"))
                            }
                            .buttonStyle(.plain)
                            .disabled(native?.voiceDisplay != nil)
                        } else {
                            VoiceCard(voice: voice, note: message.isLocal ? nil : String(localized: "暂不可播放"))
                        }
                    } else if let video = message.attachedVideo {
                        if !message.isLocal && !video.copies.isEmpty {
                            Button { openGallery(message.key) } label: {
                                VideoCard(video: video, note: String(localized: "轻点播放"), enabled: true,
                                          poster: native?.cachedVideoPoster(message.key, in: store))
                            }
                            .buttonStyle(.plain)
                        } else {
                            VideoCard(video: video, note: message.isLocal ? nil : String(localized: "暂不可播放"), enabled: false)
                        }
                    } else if let file = message.attachedFile {
                        if !message.isLocal && file.protectedPacket != nil {
                            Button { filePreview = .init(key: message.key) } label: {
                                let ready = native?.cachedFile(message.key) != nil
                                AttachmentCard(file: file, status: ready ? String(localized: "已下载") : String(localized: "查看文件"),
                                               action: ready ? "checkmark.circle" : "arrow.down.circle")
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("打开文件详情")
                        } else {
                            AttachmentCard(file: file, status: message.isLocal ? nil : String(localized: "暂不支持下载"), action: nil)
                        }
                    } else if let attached = message.attachedImage {
                        if attached.variants.isEmpty {
                            Label("图片暂不可预览", systemImage: "photo")
                                .foregroundStyle(.secondary)
                        } else {
                            Button {
                                openGallery(message.key)
                            } label: {
                                if let picture = native?.cachedConversationPicture(message.key, in: store) {
                                    InlineConversationPicture(picture: picture)
                                } else {
                                    InlineMediaPlaceholder(title: "图片", symbol: "photo")
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("查看图片")
                        }
                    } else if message.localPicture == true && message.body == "图片" {
                        Label("图片", systemImage: "photo")
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: 28)
                    } else if let link = store.webLink(in: message) {
                        Button { showWebLink(link) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Label {
                                    Text(verbatim: link.host).font(.subheadline.weight(.semibold))
                                        .lineLimit(2).truncationMode(.middle)
                                } icon: { Image(systemName: "link") }
                                Text(verbatim: link.address.absoluteString)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                            }
                            .frame(minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("先查看实际地址，再选择是否打开")
                    } else {
                        let source = store.displayBody(message)
                        let rendered = WeChatEmojiDisplay.bundled.render(source)
                        if rendered == source {
                            Text(verbatim: source).textSelection(.enabled)
                        } else {
                            Text(verbatim: rendered)
                        }
                    }
                }
                .contextMenu { messageActions(message) }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    AppPalette.bubble(outgoing: message.outgoing),
                    in: RoundedRectangle(cornerRadius: 17)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 17)
                        .strokeBorder(.primary.opacity(0.07), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if highlightedOrigin == message.id || searchAnchor == message.key {
                        RoundedRectangle(cornerRadius: 17)
                            .strokeBorder(Color.teal.opacity(0.7), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                if !message.outgoing, !message.isLocal, !store.isRecalled(message.serviceKey),
                   let native, message.attachedFile != nil || message.attachedImage != nil ||
                    message.attachedVideo != nil || message.attachedVoice != nil || message.attachedSticker != nil {
                    ForEach(native.automaticMediaActivity.rows(for: message.key)) { row in
                        AutomaticMediaStatusRow(status: row)
                            .frame(maxWidth: 220, alignment: .leading)
                    }
                }
                if let phase = store.displayRecall(message.serviceKey) {
                    Label(phase.title, systemImage: phase == .submitting ? "clock" : "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(phase == .needsReview ? Color.orange : Color.secondary)
                        .accessibilityHint(phase == .needsReview ? "下拉刷新同步结果；不会自动重试" : "")
                } else if !store.isRecalled(message.serviceKey), let phase = store.displayPhase(message) {
                    if phase == .queued {
                        VStack(alignment: .trailing, spacing: 2) {
                            Button { prepare(.queued(message.key)) } label: {
                                Label(native == nil ? "提交本机演示" : String(localized: "发送"), systemImage: "arrow.up.circle")
                                    .font(.footnote)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canSend)
                            Button(role: .destructive) {
                                cancelQueuedSend(message.key)
                            } label: {
                                Label(String(localized: "取消发送"), systemImage: "xmark.circle")
                                    .font(.footnote)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.borderless)
                            .disabled(scenePhase != .active)
                        }
                    } else {
                        Label(phase.title, systemImage: phase.symbol)
                            .font(.caption)
                            .foregroundStyle(phase == .needsReview ? Color.orange : Color.secondary)
                    }
                }
            }
            .font(.body)
            if !message.outgoing { Spacer(minLength: 40) }
        }
    }

    private func callHistoryBubble(_ record: CallHistorySummary) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "phone").font(.body.weight(.medium)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(CallHistorySummary.title).font(.subheadline.weight(.semibold))
                if let detail = record.detail {
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func showWebLink(_ link: ChatWebLink) {
        guard canView, scenePhase == .active, link.id.threadID == chat.id,
              store.isCurrentWebLink(link) else { return }
        composerFocused = false
        linkToOpen = link
    }


    private func clearFileSelection() {
        fileRequest = UUID()
        fileTask?.cancel()
        fileTask = nil
        importingFile = false
        filePreview = nil
    }

    private func readFiles(_ urls: [URL], mode: ConversationFileImport.Mode) {
        _ = beginAttachmentImport(count: urls.count, mode: mode) { allowDisk in
            { try await ConversationFileImport.read(urls, mode: mode, allowDisk: allowDisk) }
        }
    }

    private func importProviders(_ providers: [NSItemProvider]) -> Bool {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable else { return false }
        return beginAttachmentImport(count: providers.count, mode: .automatic) { allowDisk in
            let batch = try ProviderAttachmentBatch(providers, allowDisk: allowDisk)
            return { try await batch.read() }
        }
    }

    private func beginAttachmentImport(
        count: Int, mode: ConversationFileImport.Mode,
        start: (Bool) throws -> (@Sendable () async throws -> [StagedConversationAttachment])
    ) -> Bool {
        guard canSend, !importingFile, !importingVideo, !openingPhoto, scenePhase != .background,
              count > 0, attachmentReview == nil, store.attachmentBatchProgress == nil, attachmentSendTask == nil else { return false }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(count) else { return false }
        let allowDisk = native != nil
        let work: @Sendable () async throws -> [StagedConversationAttachment]
        do { work = try start(allowDisk) }
        catch {
            fileError = "未找到可导入的附件。请尝试从「文件」选取。"
            return false
        }
        importingFile = true
        fileError = nil
        let request = UUID()
        fileRequest = request
        fileTask = Task {
            let selected = Task.detached(priority: .userInitiated, operation: work)
            defer {
                if fileRequest == request { importingFile = false; fileTask = nil }
            }
            do {
                let items = try await withTaskCancellationHandler {
                    try await selected.value
                } onCancel: { selected.cancel() }
                guard !Task.isCancelled, fileRequest == request, attachmentPickIsCurrent(scope) else { return }
                appendStagedAttachments(items)
            } catch {
                guard !Task.isCancelled, fileRequest == request, attachmentPickIsCurrent(scope) else { return }
                if case ConversationFileImport.Issue.item(let number, let kind) = error {
                    let guidance: String
                    switch kind {
                    case .picture:
                        guidance = mode == .originalMedia
                            ? "请选择 25 MiB 以内、可转换为原尺寸 JPEG 的图片，也可改按原文件添加。"
                            : "请选择 50 MiB 以内的 JPEG、PNG、HEIC、HEIF、GIF 或 WebP，也可改按原文件添加。"
                    case .video: guidance = "需要两分钟以内、可压缩的本地视频，也可改按原文件添加。"
                    case .file: guidance = allowDisk
                        ? "每批最多 512 MiB，准备后的内存附件共用 64 MiB。"
                        : "离线演示的普通文件每个最多 16 MiB。"
                    }
                    fileError = "无法准备所选第 \(number) 项（\(kind.label)）。" + guidance + " 原草稿未修改。"
                } else {
                    fileError = "请检查所选文件，勿重复选择同一文件。未提交任何附件。"
                }
            }
        }
        return true
    }

    private func attachmentPickIsCurrent(_ scope: UUID?) -> Bool {
        guard canSend, scenePhase != .background else { return false }
        if let native { return scope != nil && native.attachmentStagingScope(in: store, recipient: chat.id) == scope }
        return true
    }

    private func fitsCurrentDraft(_ count: Int) -> Bool {
        let existing = store.attachmentDraft(in: chat.id)?.items.count ?? 0
        guard count <= ConversationAttachmentDraft.limit - existing else {
            attachmentError = "每个会话最多 10 项附件；原草稿未修改。"
            return false
        }
        return true
    }

    private func appendStagedAttachments(_ items: [StagedConversationAttachment]) {
        guard canSend else { return }
        if store.stageAttachments(items, in: chat.id) { composerFocused = false }
        else {
            attachmentError = "无法加入附件草稿。每个会话最多 10 项；所有草稿共用 64 MiB 内存和 512 MiB 暂存上限。原草稿未修改。"
        }
    }

    private func openAttachmentReview(_ media: ConversationAttachmentDraft) {
        guard scenePhase == .active, canSend, attachmentReview == nil, attachmentSendTask == nil,
              !openingPhoto, !importingVideo, !importingFile else { return }
        reviewedComposerText = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : composerDraftInput
        composerFocused = false
        attachmentReview = media
    }

    private func permitsCombinedText(_ text: ConversationComposerDraft) -> Bool {
        restoredComposerDraft && !composerDraftConflict && composerDraftInput == text &&
            text.valid(for: chat.id) && canSendAssistantDraft &&
            (text.quote.map { store.quoteOriginal($0) != nil } ?? true) &&
            store.permitsMentions(text.mentions, in: chat.id, everyone: text.mentionEveryone)
    }

    private func sendAttachmentsFromComposer(_ media: ConversationAttachmentDraft, text: ConversationComposerDraft?) {
        guard attachmentReview == nil else { return }
        if media.containsOriginalMedia || text?.mentionEveryone == true {
            openAttachmentReview(media)
        } else {
            beginAttachmentSend(media, order: media.items.map(\.id), text: text)
        }
    }

    private func beginAttachmentSend(_ media: ConversationAttachmentDraft, order: [UUID], text: ConversationComposerDraft?) {
        guard store.attachmentDraft(in: chat.id)?.id == media.id, attachmentSendTask == nil, canSend, scenePhase == .active,
              !openingPhoto, !importingVideo, !importingFile,
              !order.isEmpty, store.attachmentBatchProgress == nil else { return }
        let scope = native?.attachmentBatchScope(in: store, recipient: chat.id)
        guard native == nil || scope != nil else { return }
        if let text, !permitsCombinedText(text) {
            attachmentError = "文字、引用或提及已变化，请重新核对。"
            return
        }
        let reviewed = text.map { AttachmentBatchText(input: $0, composerRevision: composerDraftRevision) }
        attachmentReview = nil
        attachmentSendTask = Task {
            defer { attachmentSendTask = nil }
            if let text, !permitsCombinedText(text) {
                attachmentError = "文字、引用或提及已变化，请重新核对。"
                return
            }
            let driver: any PictureSubmissionDriver & VideoSubmissionDriver & FileSubmissionDriver & TextSubmissionDriver
            if let native { driver = native } else { driver = FixtureTextDriver() }
            let result = await store.sendAttachmentDraft(in: chat.id, revision: media.id, order: order,
                                                         confirmedRecipient: chat.id, using: driver, diskDriver: native,
                                                         text: reviewed, textDriver: driver, didQueueText: {
                clearSubmittedComposer()
            }) {
                guard canSend, scenePhase == .active else { return false }
                if let native { return native.attachmentBatchScope(in: store, recipient: chat.id) == scope }
                return true
            }
            attachmentError = attachmentBatchNotice(result, noun: text == nil ? "附件" : "文字与附件", unit: "项")
        }
    }

    private func attachmentBatchNotice(_ result: AttachmentBatchResult, noun: String, unit: String) -> String? {
        switch result {
        case .complete: return nil
        case .notStarted: return "这批\(noun)未提交。请检查会话或连接状态。"
        case .stopped(let confirmed, let total, let reason):
            let summary = "已确认 \(confirmed)/\(total) \(unit)。"
            switch reason {
            case .interrupted: return summary + "其余项目没有继续提交。"
            case .notSubmitted: return summary + "下一项未提交，后续已停止。"
            case .rejected: return summary + "下一项被拒绝，后续已停止。"
            case .needsReview: return summary + "有一项结果待确认，后续已停止。请先检查会话，不要整批重发。"
            }
        }
    }

    private func prepareVideos(_ selection: [PhotosPickerItem], original: Bool) async {
        guard !Task.isCancelled, canSend, videoImportRequest == nil, attachmentSendTask == nil,
              store.attachmentBatchProgress == nil, (1...ReviewedVideoBatch.limit).contains(selection.count),
              !original || native != nil else { return }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(selection.count) else {
            selectedVideos = []
            return
        }
        let request = UUID()
        videoImportRequest = request
        importingVideo = true
        videoError = nil
        func current() -> Bool {
            !Task.isCancelled && videoImportRequest == request && attachmentPickIsCurrent(scope) &&
                selection == selectedVideos && original == pickVideoOriginal
        }
        defer {
            if videoImportRequest == request {
                videoImportRequest = nil
                importingVideo = false
                selectedVideos = []
            }
        }
        var items: [PickedVideo] = []
        for (index, item) in selection.enumerated() {
            guard current() else { return }
            do {
                let picked: PickedVideo?
                if original {
                    picked = try await item.loadTransferable(type: PickedOriginalVideo.self)?.selection
                } else {
                    picked = try await item.loadTransferable(type: PickedVideo.self)
                }
                guard current() else { return }
                guard let picked else { throw VideoChoiceError.unsupported }
                items.append(picked)
                guard ReviewedVideoBatch(items) != nil else {
                    videoError = original
                        ? "原视频合计最多 512 MiB，播放版及封面合计最多 64 MiB。未提交任何视频。"
                        : "播放版及封面合计最多 64 MiB。未提交任何视频。"
                    return
                }
            } catch {
                guard current() else { return }
                let rule = original
                    ? "请选择两分钟以内、可生成播放版的原视频。"
                    : "请选择两分钟以内、压缩后不超过 16 MiB 的视频。"
                videoError = "无法准备第 \(index + 1) 段视频。" + rule + " 未提交任何视频。"
                return
            }
        }
        if current() { appendStagedAttachments(items.map(StagedConversationAttachment.video)) }
    }

    private func preparePhotos(_ selection: [PhotosPickerItem], original: Bool) async {
        guard !Task.isCancelled, canSend, photoImportID == nil, attachmentSendTask == nil,
              store.attachmentBatchProgress == nil, !selection.isEmpty, selection.count <= ReviewedPictureBatch.limit,
              !original || native != nil else { return }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(selection.count) else {
            if original { selectedOriginalPhotos = [] } else { selectedPhotos = [] }
            return
        }
        let request = UUID()
        photoImportID = request
        openingPhoto = true
        pictureError = nil
        func current() -> Bool {
            !Task.isCancelled && photoImportID == request && attachmentPickIsCurrent(scope) &&
                selection == (original ? selectedOriginalPhotos : selectedPhotos)
        }
        defer {
            if photoImportID == request {
                photoImportID = nil
                openingPhoto = false
                if original { selectedOriginalPhotos = [] }
                else { selectedPhotos = [] }
            }
        }

        var photos: [PickedPhoto] = []
        for (index, item) in selection.enumerated() {
            guard current() else { return }
            do {
                let picked: PickedPhoto?
                if original { picked = try await item.loadTransferable(type: PickedOriginalPhoto.self)?.photo }
                else { picked = try await item.loadTransferable(type: PickedPhoto.self) }
                guard current() else { return }
                guard let picked else { throw PhotoImportError.unsupported }
                photos.append(picked)
            } catch {
                if current() {
                    pictureError = original
                        ? "无法准备第 \(index + 1) 张原图。请选择 25 MB 以内的静态图片，或改用压缩图片。未提交任何照片。"
                        : "无法读取第 \(index + 1) 张。请选择 50 MB 以内的 JPEG、PNG 或 HEIF 静态照片。未提交任何照片。"
                }
                return
            }
        }
        if current() { appendStagedAttachments(photos.map(StagedConversationAttachment.picture)) }
    }

    private func cancelQueuedSend(_ key: MessageKey) {
        guard scenePhase == .active, canView, !confirmEveryoneSend else { return }
        guard let target = store.queuedTextCancellation(key, in: chat.id) else {
            queuedCancellationError = QueuedTextCancellationResult.noLongerQueued.failureMessage
            return
        }
        queuedCancellationError = store.cancelQueuedText(target, confirmedThread: chat.id).failureMessage
    }

    private func prepare(_ intent: PendingSend) {
        guard canSend, scenePhase == .active, !confirmEveryoneSend else { return }
        if mentionsEveryone(intent) {
            composerFocused = false
            pending = intent
            confirmEveryoneSend = true
        } else {
            dispatch(intent)
        }
    }

    private func dispatch(_ intent: PendingSend) {
        guard canSend, scenePhase == .active else { return }
        let key: MessageKey
        switch intent {
        case .compose(let body, let target, let ids, let everyone, let reply):
            guard restoredComposerDraft, !composerDraftConflict, draft == body, quoting == target,
                  mentioning == ids, mentioningEveryone == everyone else { invalid = true; return }
            if let reply, !reply.permitsQuote(target, in: store, thread: chat.id) {
                invalid = true
                return
            }
            guard let saved = store.enqueueText(body, to: chat.id, quoting: target, mentioning: ids,
                                                mentionEveryone: everyone,
                                                consuming: .editor(expectedRevision: composerDraftRevision)) else {
                if store.savedComposerDraft(in: chat.id)?.revision != composerDraftRevision {
                    composerDraftConflict = true
                } else { invalid = true }
                return
            }
            key = saved
            clearSubmittedComposer()
        case .queued(let saved):
            key = saved
        }
        if let native {
            Task { await store.submitText(key, confirmedRecipient: chat.id, using: native) }
        } else {
            Task { await store.submitText(key, confirmedRecipient: chat.id, using: FixtureTextDriver()) }
        }
    }
    private func clearSubmittedComposer() {
        composerDraftRevision = nil
        composerDraftNotSaved = false
        draft = ""
        assistantDraft = nil
        quoting = nil
        mentioning = []
        mentioningEveryone = false
    }
}

private struct PhotoBatchThumbnail: View {
    let jpeg: Data
    @State private var thumbnail: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.teal.opacity(0.10))
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.teal)
            }
        }
        .frame(height: 116)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
        .task {
            let preview = await Task.detached(priority: .utility) {
                PickedPhoto.reviewThumbnail(jpeg)
            }.value
            if !Task.isCancelled { thumbnail = preview }
        }
    }
}

@MainActor
private struct ConversationMediaGallery: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Binding var entry: ConversationMediaEntry?
    let locate: (MessageKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    private var authorized: Bool {
        scene != .background && (workspace.map { $0.phase == .connected && $0.inbox === store } ?? true)
    }

    private func permits(_ candidate: ConversationMediaEntry) -> Bool {
        authorized && entry == candidate &&
            store.conversationGalleryEntry(for: candidate.key, in: chat.id, allowChannels: workspace != nil) == candidate
    }

    var body: some View {
        Group {
            if let entry, permits(entry) {
                let items = store.conversationGallery(in: chat.id, allowChannels: workspace != nil)
                if let index = items.firstIndex(of: entry) {
                    media(entry, controls: .init(position: index, count: items.count, move: { direction in
                        guard scene == .active, permits(entry) else { return }
                        // Resolve the current neighbors again at the moment of action.
                        let current = store.conversationGallery(in: chat.id, allowChannels: workspace != nil)
                        guard let from = current.firstIndex(of: entry) else { return }
                        let target = from + direction.rawValue
                        guard current.indices.contains(target) else { return }
                        self.entry = current[target]
                    }, locate: {
                        if scene == .active, permits(entry) { locate(entry.key) }
                    }))
                    .id(entry.key)
                } else { unavailable }
            } else { unavailable }
        }
    }

    @ViewBuilder
    private func media(_ entry: ConversationMediaEntry, controls: ConversationGalleryControls) -> some View {
        switch entry.kind {
        case .image:
            PicturePreviewPanel(key: entry.key, store: store, workspace: workspace,
                                permits: { permits(entry) }, gallery: controls)
        case .video:
            VideoPlaybackPanel(key: entry.key, store: store, workspace: workspace,
                               permits: { permits(entry) }, gallery: controls)
        case .channels:
            if let workspace {
                ChannelsPlaybackPanel(key: entry.key, store: store, workspace: workspace,
                                      permits: { permits(entry) }, gallery: controls)
            } else { unavailable }
        }
    }

    private var unavailable: some View {
        NavigationStack {
            ContentUnavailableView("媒体已不可查看", systemImage: "lock",
                                   description: Text("原消息可能已撤回，或账户已断开。"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct ConversationGalleryControls: View {
    let position: Int
    let count: Int
    let move: (ConversationMediaEntry.Direction) -> Void
    let locate: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            arrow(.previous, enabled: position > 0, title: "上一项", symbol: "chevron.backward")
            Text("\(position + 1) / \(count)")
                .font(.subheadline.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityLabel(String(localized: "media.item.position", defaultValue: "第 \(position + 1) 项，共 \(count) 项"))
            arrow(.next, enabled: position + 1 < count, title: "下一项", symbol: "chevron.forward")
            Spacer(minLength: 4)
            Button(action: locate) {
                Image(systemName: "scope").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("定位原消息")
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(.teal)
        .padding(.horizontal, 10)
        .background(.bar)
    }

    private func arrow(_ direction: ConversationMediaEntry.Direction, enabled: Bool,
                       title: LocalizedStringKey, symbol: String) -> some View {
        Button { move(direction) } label: {
            Image(systemName: symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(Text(title))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

private struct InlineMediaPlaceholder: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: ConversationMediaTileSize.landscape.width, height: ConversationMediaTileSize.landscape.height)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct InlineConversationPicture: View {
    let picture: PicturePresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @State private var started = Date()
    @State private var visible = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30,
                                paused: !picture.isAnimated || reduceMotion || scene != .active || !visible)) { context in
            let elapsed = picture.endTime.map { min($0, context.date.timeIntervalSince(started)) }
                ?? context.date.timeIntervalSince(started)
            let index = reduceMotion ? 0 : picture.frameIndex(at: elapsed)
            let frame = picture.images[index]
            let tile = ConversationMediaTileSize.fitting(width: picture.images[0].width, height: picture.images[0].height)
            Image(decorative: frame, scale: 1)
                .resizable().scaledToFit()
                .frame(width: tile.width, height: tile.height)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .onGeometryChange(for: Bool.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return false }
            return AutomaticMediaItem.visibleEnough(proxy.frame(in: .scrollView(axis: .vertical)), in: viewport.size)
        } action: { showing in
            visible = showing
            if showing { started = .now }
        }
        .onDisappear { visible = false }
        .accessibilityLabel("图片预览")
    }
}

private struct VideoCard: View {
    let video: AttachedVideo
    let note: String?
    let enabled: Bool
    var poster: CGImage? = nil

    var body: some View {
        if let poster {
            let tile = ConversationMediaTileSize.fitting(width: poster.width, height: poster.height)
            Image(decorative: poster, scale: 1)
                .resizable().scaledToFit()
                .frame(width: tile.width, height: tile.height)
                .background(.black.opacity(0.92))
                .overlay { Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
                    .shadow(radius: 3) }
                .overlay(alignment: .bottomTrailing) {
                    if let duration = video.durationLabel {
                        Text(duration).font(.caption.monospacedDigit()).foregroundStyle(.white)
                            .padding(4).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                            .padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(["视频", video.durationLabel, note].compactMap { $0 }.joined(separator: "，"))
        } else if enabled {
            InlineMediaPlaceholder(title: video.durationLabel.map { "视频 · " + $0 } ?? "视频", symbol: "play.rectangle")
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: "play.rectangle.fill")
                .font(.title2)
                .foregroundStyle(.teal)
                .frame(width: 44, height: 44)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("视频").font(.subheadline.weight(.semibold))
                let detail = [video.durationLabel, note].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            if enabled { Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true) }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private final class VideoPlayback {
    private let clip: AnyObject
    let player: AVPlayer

    init(clip: AnyObject, asset: AVURLAsset) {
        self.clip = clip
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.allowsExternalPlayback = false
    }
}

@MainActor
struct ArchiveAttachmentPreview: View {
    let claim: LocalArchiveReader.Preview
    let store: DemoStore
    let workspace: NativeWorkspace?
    let permits: () -> Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if permits() {
            switch claim.kind {
            case .image:
                PicturePreviewPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .file:
                FileDownloadPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .video:
                VideoPlaybackPanel(key: claim.key, store: store, workspace: workspace, enrichMetadata: false, permits: permits)
            case .voice:
                VoicePlaybackPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .sticker:
                StickerPreviewPanel(key: claim.key, store: store, workspace: workspace,
                                    allowsLibraryChanges: false, permits: permits)
            case .channels:
                if let workspace {
                    ChannelsPlaybackPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
                } else { unavailable }
            }
        } else { unavailable }
    }

    private var unavailable: some View {
        NavigationStack {
            ContentUnavailableView("附件已不可预览", systemImage: "lock",
                                   description: Text("原消息可能已撤回，或读取授权已结束。"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
    }
}

@MainActor
private struct VideoPlaybackPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var enrichMetadata = true
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var selected: VideoKind?
    @State private var playback: VideoPlayback?
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var loading = false
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var staging: AttachmentStaging?
    @State private var verified: StagedVideo?
    @State private var exportSelection: StagedVideo?
    @State private var receivedBytes: UInt64 = 0
    @State private var exported = false

    private var available: AttachedVideo? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let video = store.video(for: key), !video.copies.isEmpty else { return nil }
        return video
    }

    var body: some View {
        NavigationStack {
            Group {
                if let video = available,
                   let copy = video.copies.first(where: { $0.kind == selected }) ?? video.copies.first {
                    VStack(alignment: .leading, spacing: 16) {
                        if video.copies.count > 1 {
                            Picker("视频版本", selection: Binding {
                                copy.kind
                            } set: { next in
                                clear()
                                selected = next
                            }) {
                                ForEach(video.copies, id: \.kind) { entry in Text(entry.kind.title).tag(entry.kind) }
                            }
                            .pickerStyle(.segmented)
                        }
                        if let playback {
                            VideoPlayer(player: playback.player)
                                .frame(minHeight: 220, maxHeight: 440)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "play.rectangle").font(.largeTitle).foregroundStyle(.teal).accessibilityHidden(true)
                                Text(failed ? String(localized: "暂时无法下载") : (verified != nil ? String(localized: "已校验，可以保存") : String(localized: "下载后播放"))).font(.headline)
                                if failed, let failureLog { DownloadLogButton(diagnostic: failureLog) }
                                Text(ByteCountFormatter.string(fromByteCount: Int64(copy.byteCount), countStyle: .file))
                                    .font(.subheadline).foregroundStyle(.secondary)
                                if loading {
                                    ProgressView(value: Double(min(receivedBytes, copy.byteCount)), total: Double(copy.byteCount)) {
                                        Text(receivedBytes < copy.byteCount ? String(localized: "正在下载…") : String(localized: "正在校验…"))
                                    }
                                    .padding(.horizontal, 20)
                                    Button("取消下载", role: .cancel) { clear() }
                                } else if verified == nil {
                                    let cached = workspace?.cachedVideo(key, kind: copy.kind) != nil
                                    Button(cached ? String(localized: "播放已下载的视频") : (failed ? String(localized: "重试下载") : String(localized: "下载视频"))) { load(copy, from: video) }
                                        .buttonStyle(.borderedProminent)
                                        .frame(minHeight: 44)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 260)
                            .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                        }
                        if let verified {
                            Button {
                                if available == video && verified.ready { exportSelection = verified }
                            } label: {
                                Label(exported ? String(localized: "已保存 · 再存一份") : String(localized: "保存到「文件」"), systemImage: "square.and.arrow.down")
                            }
                            .buttonStyle(.bordered)
                            if playback != nil, let source = PhotosMediaSource(video: verified) {
                                PhotosMediaSaveButton(source: source) {
                                    scene == .active && available == video && self.verified === verified &&
                                        playback != nil && exportSelection == nil
                                }
                                .id(source.id)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding()
                } else {
                    ContentUnavailableView("视频已不可查看", systemImage: "lock")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { gallery }
            .navigationTitle("视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .task(id: key) {
            if permits(), enrichMetadata, workspace == nil || workspace?.inbox === store { store.enrichVideo(for: key) }
        }
        .task(id: CachedVideoDemand(video: available, kind: selected, active: scene == .active)) {
            guard !Task.isCancelled, scene == .active, !loading, playback == nil,
                  let workspace, let video = available,
                  let copy = video.copies.first(where: { $0.kind == selected }) ?? video.copies.first,
                  let ready = await workspace.restoreCachedVideo(key, kind: copy.kind, in: store, permits: permits),
                  !Task.isCancelled, scene == .active, available == video else { return }
            load(copy, from: video, ready: ready)
        }
        .task(id: staging?.id) {
            guard let target = staging else { return }
            while staging === target, !Task.isCancelled {
                receivedBytes = target.currentBytes
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .sheet(item: $exportSelection) { movie in
            VerifiedAttachmentExporter(file: movie.staging, exportURL: movie.url) { saved in
                if saved, available != nil, verified === movie { exported = true }
                exportSelection = nil
            }
        }
        .onChange(of: available) { _, _ in clear() }
        .onChange(of: scene) { _, next in if next == .background { clear() } }
        .onDisappear { clear() }
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        playback?.player.pause()
        playback?.player.replaceCurrentItem(with: nil)
        playback = nil
        staging = nil
        verified = nil
        exportSelection = nil
        receivedBytes = 0
        exported = false
        loading = false
        failed = false
        failureLog = nil
    }

    private struct CachedVideoDemand: Equatable {
        let video: AttachedVideo?
        let kind: VideoKind?
        let active: Bool
    }

    private func load(_ copy: VideoCopy, from video: AttachedVideo, ready: StagedVideo? = nil) {
        guard !loading, available == video else { return }
        let cached = ready ?? workspace?.cachedVideo(key, kind: copy.kind)
        let target = cached == nil ? (try? copy.makeStaging(allowStandardRepresentation: workspace != nil)) : nil
        guard cached != nil || target != nil else {
            failed = true
            failureLog = .init(.video(copy.kind), .storage, .storage)
            return
        }
        let request = UUID()
        token = request
        loading = true
        failed = false
        failureLog = nil
        staging = target
        receivedBytes = 0
        pending = Task {
            defer {
                if token == request { loading = false; pending = nil; staging = nil }
            }
            do {
                let movie: StagedVideo
                if let cached, cached.ready {
                    movie = cached
                } else if let target {
                    if let workspace {
                        let receipt = try await workspace.downloadVideo(key, copy: copy.kind, into: target, permits: permits)
                        movie = try StagedVideo(staging: target, kind: copy.kind, receipt: receipt)
                    } else {
                        try target.writeDemo(store.demoVideo(for: key, copy: copy.kind))
                        movie = try StagedVideo(staging: target, kind: copy.kind, format: .mp4)
                    }
                } else {
                    failed = true
                    failureLog = .init(.video(copy.kind), .prepare, .unavailable)
                    return
                }
                guard !Task.isCancelled, token == request, available == video else { return }
                verified = movie
                let asset = movie.asset
                guard (try? await asset.load(.isPlayable)) == true,
                      let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
                      !Task.isCancelled, token == request, available == video else {
                    if !Task.isCancelled, token == request, available == video {
                        failed = true
                        failureLog = .init(.video(copy.kind), .decode, .unsupported)
                    }
                    return
                }
                playback = VideoPlayback(clip: movie, asset: asset)
                await workspace?.publishCachedVideo(movie, key: key, kind: copy.kind) {
                    permits() && token == request && available == video && scene == .active
                }
            } catch {
                if !Task.isCancelled, token == request, available == video {
                    failed = true
                    failureLog = .init(.video(copy.kind), error: error)
                }
            }
        }
    }
}

@MainActor
private struct ChannelsPlaybackPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var playback: VideoPlayback?
    @State private var verified: StagedChannelsVideo?
    @State private var exportCopy: StagedChannelsVideo?
    @State private var savedCopy = false
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var receivedBytes: UInt64 = 0

    private var available: LinkCard? {
        guard permits(), scene != .background, workspace.phase == .connected, workspace.inbox === store else { return nil }
        return store.channelsCard(for: key)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let card = available {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            ChannelsLinkCardView(card: card, key: key, store: store, workspace: workspace, permits: permits)
                            if let playback {
                                VideoPlayer(player: playback.player)
                                    .frame(minHeight: 240, maxHeight: 440)
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                if let verified, admitsExport(verified) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Button {
                                            guard scene == .active, exportCopy == nil, admitsExport(verified) else { return }
                                            playback.player.pause()
                                            exportCopy = verified
                                        } label: {
                                            Label(savedCopy ? String(localized: "已保存 · 再存一份") : String(localized: "保存视频到「文件」"),
                                                  systemImage: "square.and.arrow.down")
                                                .frame(minHeight: 44)
                                        }
                                        .buttonStyle(.bordered)
                                        if let source = PhotosMediaSource(channels: verified) {
                                            PhotosMediaSaveButton(source: source) {
                                                scene == .active && exportCopy == nil && admitsExport(verified)
                                            }
                                            .id(source.id)
                                        }
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(verified.byteCount), countStyle: .file))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                            } else {
                                VStack(spacing: 12) {
                                    Image(systemName: failed ? "exclamationmark.circle" : "play.rectangle.fill")
                                        .font(.largeTitle).foregroundStyle(.teal).accessibilityHidden(true)
                                    Text(failed ? String(localized: "暂时无法下载视频") : String(localized: "下载后播放或保存")).font(.headline)
                                    Text(failed ? String(localized: "请检查连接和视频是否仍可播放。") :
                                            "通过当前微信账户加载，支持 32 MiB 以内的单个视频。")
                                        .font(.footnote).foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    if failed, let failureLog { DownloadLogButton(diagnostic: failureLog) }
                                    if pending != nil {
                                        ProgressView(receivedBytes > 0
                                            ? String(localized: "media.received.pending", defaultValue: "已接收 \(ByteCountFormatter.string(fromByteCount: Int64(receivedBytes), countStyle: .file)) · 尚未校验")
                                            : String(localized: "正在连接视频服务…"))
                                        Button("取消下载", role: .cancel) { clear() }
                                            .frame(minHeight: 44)
                                    } else {
                                        Button(failed ? String(localized: "重试下载") : String(localized: "下载视频")) { load(card) }
                                            .buttonStyle(.borderedProminent).frame(minHeight: 44)
                                    }
                                }
                                .padding().frame(maxWidth: .infinity, minHeight: 230)
                                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                            }
                        }
                        .padding()
                    }
                } else {
                    ContentUnavailableView("视频号视频已不可查看", systemImage: "lock")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { gallery }
            .navigationTitle("视频号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .sheet(item: $exportCopy) { selected in
            if admitsExport(selected) {
                VerifiedAttachmentExporter(file: selected.staging, exportURL: selected.url) { saved in
                    if saved, admitsExport(selected) { savedCopy = true }
                    if exportCopy?.id == selected.id { exportCopy = nil }
                }
            } else {
                ContentUnavailableView("视频已不可保存", systemImage: "lock")
            }
        }
        .onChange(of: available?.channelsPacket) { _, _ in clear() }
        .onDisappear { clear() }
    }

    private func admitsExport(_ copy: StagedChannelsVideo) -> Bool {
        verified === copy && copy.canExport(account: workspace.account, key: key, card: available)
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        receivedBytes = 0
        playback?.player.pause()
        playback?.player.replaceCurrentItem(with: nil)
        playback = nil
        exportCopy = nil
        verified = nil
        savedCopy = false
        failed = false
        failureLog = nil
    }

    private func load(_ card: LinkCard) {
        guard scene == .active, pending == nil, available == card,
              let source = ChannelsVideoSource(account: workspace.account, key: key, card: card) else { return }
        let request = UUID()
        token = request
        failed = false
        failureLog = nil
        receivedBytes = 0
        pending = Task {
            defer { if token == request { pending = nil } }
            do {
                let movie = try await workspace.downloadChannels(key, onBytes: { bytes in
                    if token == request { receivedBytes = bytes }
                }, permits: {
                    token == request && source.matches(account: workspace.account, key: key, card: available)
                })
                guard !Task.isCancelled, token == request,
                      movie.canExport(account: workspace.account, key: key, card: available) else { return }
                verified = movie
                playback = VideoPlayback(clip: movie, asset: movie.asset)
            } catch {
                if !Task.isCancelled, token == request,
                   source.matches(account: workspace.account, key: key, card: available) {
                    failed = true
                    failureLog = .init(.channels, error: error)
                }
            }
        }
    }
}

private struct FileSelection: Identifiable {
    let key: MessageKey
    var id: MessageKey { key }
}

private struct AttachmentCard: View {
    let file: AttachedFile
    let status: String?
    let action: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.teal)
                .frame(width: 40, height: 44)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                let detail = [file.sizeLabel, status].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let action {
                Spacer(minLength: 4)
                Image(systemName: action).font(.body).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct ConversationAttachmentReview: View {
    let draft: ConversationAttachmentDraft
    let recipient: String
    let simulated: Bool
    let text: ConversationComposerDraft?
    let quotePreview: String?
    let textPermitted: Bool
    let saveOrder: ([UUID]) -> Void
    let submit: ([UUID], Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var items: [StagedConversationAttachment]
    @State private var includeText: Bool

    init(draft: ConversationAttachmentDraft, recipient: String, simulated: Bool,
         text: ConversationComposerDraft?, quotePreview: String?, textPermitted: Bool,
         saveOrder: @escaping ([UUID]) -> Void, submit: @escaping ([UUID], Bool) -> Void) {
        self.draft = draft
        self.recipient = recipient
        self.simulated = simulated
        self.text = text
        self.quotePreview = quotePreview
        self.textPermitted = textPermitted
        self.saveOrder = saveOrder
        self.submit = submit
        _items = State(initialValue: draft.items)
        _includeText = State(initialValue: text != nil)
    }

    var body: some View {
        let order = items.map(\.id)
        let bytes = items.reduce(UInt64(0)) { $0 + $1.memoryBytes + $1.stagedBytes }
        NavigationStack {
            List {
                Section("发送到") {
                    Label(recipient, systemImage: "bubble.left")
                    LabeledContent("附件合计", value: size(bytes))
                }
                if let text {
                    Section("文字消息") {
                        Toggle("一并发送文字", isOn: $includeText)
                        if includeText {
                            if let quotePreview {
                                Label(quotePreview, systemImage: "quote.bubble")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if text.mentionEveryone {
                                Label("将提醒群内所有人", systemImage: "at").foregroundStyle(.orange)
                            } else if !text.mentions.isEmpty {
                                Text(String(localized: "media.attachment.mentions", defaultValue: "将提及 \(text.mentions.count) 位群成员"))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Text(verbatim: text.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .textSelection(.enabled)
                            if !textPermitted {
                                Text("文字、引用或提及已变化；返回可重新核对。")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                Section {
                    if items.isEmpty {
                        ContentUnavailableView("没有待发送的附件", systemImage: "paperclip")
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        HStack(spacing: 12) {
                            Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            attachmentRow(entry)
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { items.remove(atOffsets: $0) }
                } header: {
                    Text("附件发送顺序")
                } footer: {
                    Text(simulated ? String(localized: "仅在本机演示，不会上传。") :
                         "点「编辑」可排序或移除。原图和原视频可能保留拍摄信息。选了文字时，文字确认后才发送附件。")
                }
            }
            .navigationTitle("核对附件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 5) {
                    Button { submit(order, includeText) } label: {
                        Label(simulated ? String(localized: "本机演示") :
                              (includeText && text?.mentionEveryone == true ? String(localized: "发送并提醒所有人") : String(localized: "发送")),
                              systemImage: "arrow.up.circle.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(items.isEmpty || (includeText && !textPermitted))
                    Button("保留编辑，不发送") { saveOrder(order) }
                        .font(.footnote)
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(.regularMaterial)
            }
        }
    }

    @ViewBuilder
    private func attachmentRow(_ entry: StagedConversationAttachment) -> some View {
        switch entry {
        case .file(let item):
            AttachmentCard(file: item.summary,
                           status: item.summary.sourceSHA256 != nil ? String(localized: "分段上传并回读校验") : nil, action: nil)
        case .picture(let item):
            PhotoBatchThumbnail(jpeg: item.picture.jpeg)
                .frame(width: 64, height: 60)
                .clipped()
            let title = item.picture.original == nil ? String(localized: "压缩图片") :
                (item.picture.convertedToJPEG ? String(localized: "原尺寸 JPEG（已转换）") : String(localized: "原图"))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                if item.firstFrameOnly {
                    Text("动图仅发送首帧")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(size(entry.memoryBytes + entry.stagedBytes)).font(.caption).foregroundStyle(.secondary)
            }
        case .video(let item):
            if let poster = UIImage(data: item.payload.poster) {
                Image(uiImage: poster).resizable().scaledToFill()
                    .frame(width: 64, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.payload.original == nil ? String(localized: "压缩视频") : String(localized: "原视频及播放版")).font(.subheadline.weight(.semibold))
                Text(String(localized: "media.video.duration", defaultValue: "\(item.payload.seconds) 秒 · \(size(entry.memoryBytes + entry.stagedBytes))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func size(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}

/// Uses the system picker to copy a verified local URL, not a FileWrapper
/// that might load a large attachment back into memory.
struct VerifiedAttachmentExporter: UIViewControllerRepresentable {
    let file: AttachmentStaging
    var exportURL: URL? = nil
    let completion: (Bool) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (Bool) -> Void

        init(completion: @escaping (Bool) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(!urls.isEmpty)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion(false) }
    }

    func makeCoordinator() -> Coordinator { .init(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [exportURL ?? file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
}

@MainActor
private struct FileDownloadPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var permits: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var pending: AttachmentStaging?
    @State private var verified: AttachmentStaging?
    @State private var exportSelection: AttachmentStaging?
    @State private var transfer: Task<Void, Never>?
    @State private var receivedBytes: UInt64 = 0
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var exported = false
    private var checkedCopy: AttachmentStaging? { verified ?? workspace?.cachedFile(key) }

    private var available: AttachedFile? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let file = store.file(for: key), file.protectedPacket != nil else { return nil }
        return file
    }

    var body: some View {
        NavigationStack {
            Group {
                if let file = available {
                    Form {
                        Section {
                            AttachmentCard(file: file, status: exported ? String(localized: "已保存") : (checkedCopy == nil ? nil : String(localized: "已下载")), action: nil)
                        }
                        Section {
                            if let verified = checkedCopy {
                                Button {
                                    if available == file && verified.ready { exportSelection = verified }
                                } label: {
                                    Label("保存到「文件」", systemImage: "square.and.arrow.down")
                                }
                            } else if let pending {
                                VStack(alignment: .leading, spacing: 8) {
                                    ProgressView(value: Double(receivedBytes), total: Double(pending.expectedBytes)) {
                                        Text(receivedBytes < pending.expectedBytes ? String(localized: "正在下载…") : String(localized: "正在校验…"))
                                    }
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(receivedBytes), countStyle: .file)
                                         + " / " + (file.sizeLabel ?? ""))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                Button("取消下载", role: .destructive) { clear() }
                            } else {
                                Button { download(file) } label: {
                                    Label(failed ? String(localized: "重新下载") : String(localized: "下载文件"), systemImage: "arrow.down.circle")
                                }
                            }
                            if failed {
                                Text("暂时无法获取已校验的文件。请检查连接和剩余存储空间。")
                                    .font(.footnote).foregroundStyle(.secondary)
                                if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                            }
                        } footer: {
                            Text("校验通过后才可保存。文件不会自动打开。")
                        }
                    }
                } else {
                    ContentUnavailableView("文件已不可查看", systemImage: "lock")
                }
            }
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .task(id: scene == .active ? available : nil) {
            guard scene == .active, pending == nil, checkedCopy == nil, let file = available, let workspace,
                  let cached = await workspace.restoreCachedFile(key, in: store, permits: permits),
                  !Task.isCancelled, scene == .active, pending == nil, available == file else { return }
            verified = cached
        }
        .task(id: pending?.id) {
            guard let staging = pending else { return }
            while pending === staging, !Task.isCancelled {
                receivedBytes = min(staging.currentBytes, staging.expectedBytes)
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .sheet(item: $exportSelection) { staging in
            VerifiedAttachmentExporter(file: staging) { saved in
                if saved, available != nil, checkedCopy === staging { exported = true }
                exportSelection = nil
            }
        }
        .onChange(of: available) { _, _ in clear() }
        .onChange(of: scene) { _, next in if next == .background { clear() } }
        .onDisappear { clear() }
    }

    private func clear() {
        transfer?.cancel()
        transfer = nil
        pending = nil
        exportSelection = nil
        verified = nil
        receivedBytes = 0
        failed = false
        failureLog = nil
        exported = false
    }

    private func download(_ file: AttachedFile) {
        guard pending == nil, available == file else { return }
        failed = false
        failureLog = nil
        let staging: AttachmentStaging
        do {
            staging = try AttachmentStaging(file: file)
        } catch {
            failed = true
            failureLog = .init(.file, error: error, stage: .storage)
            return
        }
        pending = staging
        receivedBytes = 0
        transfer = Task {
            defer {
                if pending === staging { pending = nil; transfer = nil }
            }
            do {
                if let workspace { try await workspace.downloadFile(key, into: staging, permits: permits) }
                else { try staging.writeDemo(store.demoFile(for: key)) }
                guard !Task.isCancelled, pending === staging, available == file, staging.ready else { return }
                verified = staging
            } catch {
                if !Task.isCancelled, pending === staging, available == file {
                    failed = true
                    failureLog = .init(.file, error: error)
                }
            }
        }
    }
}

@MainActor
private struct PicturePreviewPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var quoted = false
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var requested: PictureVariant?
    @State private var picture: PicturePresentation?
    @State private var playingSince: Date?
    @State private var pausedAt: TimeInterval = 0
    @State private var loading = false
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var retryCount = 0
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var previewOperation: UUID?
    @State private var originalOffer: OriginalPictureOffer?
    @State private var originalPending: AttachmentStaging?
    @State private var originalTransfer: Task<Void, Never>?
    @State private var verifiedOriginal: StagedOriginalPicture?
    @State private var exportingOriginal: StagedOriginalPicture?
    @State private var downloadedBytes: UInt64 = 0
    @State private var originalFailed = false
    @State private var originalFailureLog: DownloadDiagnostic?
    @State private var originalExported = false
    private var checkedOriginal: StagedOriginalPicture? { verifiedOriginal ?? (quoted ? nil : workspace?.cachedOriginal(key)) }

    private var offer: AttachedPicture? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        return quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
    }
    private var previews: [PictureVariant] {
        (offer?.variants ?? []).filter { kind in
            kind != .original || (originalOffer?.expectedBytes ?? 0) <= StagedOriginalPicture.maxOriginalPreviewBytes
        }
    }
    private var previewVariant: PictureVariant? {
        requested.flatMap { previews.contains($0) ? $0 : nil } ?? previews.first
    }
    private var requestID: String {
        (previewVariant?.rawValue ?? "none") + ":" + String(retryCount) + (scene == .active ? ":active" : "")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if offer != nil {
                    if previews.count > 1 {
                        Picker("版本", selection: Binding(
                            get: { previewVariant ?? .standard },
                            set: { requested = $0 }
                        )) {
                            ForEach(previews) { variant in Text(variant.title).tag(variant) }
                        }
                        .pickerStyle(.segmented)
                        .disabled(loading || originalPending != nil)
                        .padding(.horizontal)
                    }
                    if loading {
                        ProgressView("正在加载图片").frame(maxHeight: .infinity)
                    } else if let picture = picture ?? (previewVariant == nil && scene == .active && !quoted
                                ? workspace?.cachedConversationPicture(key, in: store) : nil) {
                        GeometryReader { proxy in
                            ScrollView([.vertical, .horizontal]) {
                                let factor = min(max(zoom * pinch, 1), 4)
                                pictureCanvas(picture)
                                    .frame(width: proxy.size.width * factor, height: proxy.size.height * factor)
                                    .contentShape(Rectangle())
                                    .accessibilityLabel(picture.isAnimated ? String(localized: "动图预览") : String(localized: "图片预览"))
                            }
                            .scrollDisabled(gallery != nil && zoom == 1 && pinch == 1)
                            .simultaneousGesture(DragGesture(minimumDistance: 30)
                                .onEnded { drag in
                                    guard zoom == 1, pinch == 1, scene == .active,
                                          let gallery, let direction = ConversationMediaEntry.swipe(
                                            horizontal: Double(drag.translation.width),
                                            vertical: Double(drag.translation.height)) else { return }
                                    gallery.move(direction)
                                }, including: gallery != nil && zoom == 1 && pinch == 1 ? .all : .none)
                            .simultaneousGesture(MagnificationGesture()
                                .updating($pinch) { value, state, _ in state = value }
                                .onEnded { scale in zoom = min(max(zoom * scale, 1), 4) })
                            .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
                        }
                        if picture.isAnimated {
                            Button {
                                togglePlayback(picture)
                            } label: {
                                Label(playingSince == nil ? String(localized: "播放动图") : String(localized: "暂停动图"),
                                      systemImage: playingSince == nil ? "play.fill" : "pause.fill")
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 32)
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                        } else {
                            Text(picture.limited
                                 ? (originalOffer == nil ? String(localized: "动图过大，仅显示首帧。") : String(localized: "动图过大，仅显示首帧；可下载原图。"))
                                 : String(localized: "预览不会自动保存"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        ContentUnavailableView {
                            Label(previewVariant == nil && originalOffer != nil ? String(localized: "可下载原图")
                                  : (failed ? String(localized: "暂时无法加载图片") : String(localized: "准备预览")), systemImage: "photo")
                        } description: {
                            Text(previewVariant == nil && originalOffer != nil ? String(localized: "这张图没有可用的小图预览。")
                                 : (failed ? String(localized: "请检查连接，或尝试其他版本。") : String(localized: "按需获取，不会自动保存。")))
                        } actions: {
                            if failed {
                                Button("重试") { retryCount += 1 }
                                if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("图片已不可查看", systemImage: "lock",
                                           description: Text("消息可能已撤回，或账户已断开。"))
                }
            }
            .padding(.vertical, 8)
            .safeAreaInset(edge: .top, spacing: 0) { gallery }
            .navigationTitle("图片预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if offer != nil, let originalOffer {
                    originalControls(originalOffer)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.regularMaterial)
                }
            }
            .task(id: requestID) { await load() }
            .task(id: originalPending?.id) {
                guard let staging = originalPending else { return }
                while originalPending === staging, !Task.isCancelled {
                    downloadedBytes = min(staging.currentBytes, staging.boundary.limit)
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
            .sheet(item: $exportingOriginal) { original in
                VerifiedAttachmentExporter(file: original.staging, exportURL: original.url) { saved in
                    if saved, offer != nil, checkedOriginal?.id == original.id { originalExported = true }
                    exportingOriginal = nil
                }
            }
            .onChange(of: offer, initial: true) { _, next in
                clearOriginal()
                clearPreview()
                originalOffer = next.flatMap { _ in workspace?.originalPictureOffer(key, quoted: quoted) }
                retryCount += 1
            }
            .onChange(of: scene) { _, phase in
                if phase != .active { pausePlayback() }
                if phase == .background { clearPreview(); clearOriginal() }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { pausePlayback() }
            }
            .onDisappear { clearPreview(); clearOriginal() }
        }
    }

    @ViewBuilder
    private func pictureCanvas(_ picture: PicturePresentation) -> some View {
        if picture.isAnimated {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: playingSince == nil)) { tick in
                let elapsed = position(at: tick.date)
                let ended = picture.endTime.map { elapsed >= $0 } ?? false
                Image(decorative: picture.images[picture.frameIndex(at: elapsed)], scale: 1)
                    .resizable().scaledToFit()
                    .onChange(of: ended) { _, finished in
                        if finished, let end = picture.endTime {
                            playingSince = nil
                            pausedAt = end
                        }
                    }
            }
        } else {
            Image(decorative: picture.images[0], scale: 1).resizable().scaledToFit()
        }
    }

    private func position(at date: Date) -> TimeInterval {
        pausedAt + (playingSince.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    private func togglePlayback(_ picture: PicturePresentation) {
        guard scene == .active else { return }
        if playingSince != nil {
            pausePlayback()
        } else {
            if let end = picture.endTime, pausedAt >= end { pausedAt = 0 }
            playingSince = .now
        }
    }

    private func pausePlayback() {
        guard playingSince != nil else { return }
        pausedAt = position(at: .now)
        playingSince = nil
    }

    private func clearPreview() {
        picture = nil
        playingSince = nil
        pausedAt = 0
    }

    private func originalControls(_ originalOffer: OriginalPictureOffer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let staging = originalPending {
                switch staging.boundary {
                case .exact(let size):
                    ProgressView(value: Double(downloadedBytes), total: Double(size)) {
                        Text(downloadedBytes == size ? String(localized: "正在校验原图…") : String(localized: "正在下载原图…"))
                    }
                case .atMost:
                    ProgressView("正在下载并校验原图…")
                    if downloadedBytes > 0 {
                        Text(String(localized: "media.received", defaultValue: "已接收 \(pictureSizeLabel(downloadedBytes))"))
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Button("取消下载", role: .cancel) { clearOriginal() }
            } else if let original = checkedOriginal {
                Button {
                    guard permits(), scene == .active, workspace?.originalPictureOffer(key, quoted: quoted) == originalOffer,
                          original.ready else { return }
                    exportingOriginal = original
                } label: {
                    Label(originalExported ? String(localized: "再次保存原图") : String(localized: "保存原图到「文件」"), systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                if let source = PhotosMediaSource(picture: original), let currentOffer = offer {
                    PhotosMediaSaveButton(source: source) {
                        scene == .active && offer == currentOffer && checkedOriginal?.id == original.id &&
                            workspace?.originalPictureOffer(key, quoted: quoted) == originalOffer && exportingOriginal == nil
                    }
                    .id(source.id)
                }
                Text(pictureSizeLabel(original.byteCount))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Text(original.format == .wxgf
                     ? String(localized: "这是微信原始格式（WXGF），系统可能无法直接打开。")
                     : String(localized: "按原文件保存，可能包含拍摄时间、位置等信息。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button { downloadOriginal(originalOffer) } label: {
                    HStack {
                        Label(originalFailed ? String(localized: "重新下载原图") : String(localized: "下载原图"), systemImage: "arrow.down.circle")
                        Spacer()
                        Text(originalOffer.expectedBytes.map(pictureSizeLabel) ?? String(localized: "大小未知"))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .disabled(loading || scene != .active)
                if originalFailed {
                    Text("未取得可校验的原图。文件可能已过期，请也检查连接和存储空间。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let originalFailureLog { DownloadLogButton(diagnostic: originalFailureLog) }
                }
            }
        }
    }

    private func pictureSizeLabel(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func clearOriginal() {
        originalTransfer?.cancel()
        originalTransfer = nil
        originalPending = nil
        exportingOriginal = nil
        verifiedOriginal = nil
        downloadedBytes = 0
        originalFailed = false
        originalFailureLog = nil
        originalExported = false
    }

    private func downloadOriginal(_ originalOffer: OriginalPictureOffer) {
        guard originalPending == nil, scene == .active, let workspace, let offer,
              workspace.originalPictureOffer(key, quoted: quoted) == originalOffer else { return }
        originalFailed = false
        originalFailureLog = nil
        let staging: AttachmentStaging
        do { staging = try StagedOriginalPicture.prepare(originalOffer) }
        catch {
            originalFailed = true
            originalFailureLog = .init(.originalPicture, error: error, stage: .storage)
            return
        }
        originalPending = staging
        downloadedBytes = 0
        originalTransfer = Task {
            defer {
                if originalPending === staging { originalPending = nil; originalTransfer = nil }
            }
            do {
                let result = try await workspace.downloadOriginalPicture(key, into: staging, quoted: quoted, permits: permits)
                guard !Task.isCancelled, originalPending === staging, self.offer == offer,
                      scene == .active, result.ready else { return }
                verifiedOriginal = result
            } catch {
                if !Task.isCancelled, originalPending === staging, self.offer == offer {
                    originalFailed = true
                    originalFailureLog = .init(.originalPicture, error: error)
                }
            }
        }
    }

    private func load() async {
        guard scene == .active, let offer, let variant = previewVariant else {
            clearPreview()
            loading = false
            return
        }
        let operation = UUID()
        previewOperation = operation
        clearPreview()
        zoom = 1
        failed = false
        failureLog = nil
        loading = true
        defer { if previewOperation == operation { loading = false } }
        do {
            let shown: PicturePresentation
            if let workspace { shown = try await workspace.previewPicture(key, using: variant, quoted: quoted, permits: permits) }
            else {
                let demo = try store.demoPicture(for: key, variant: variant)
                shown = try await PicturePreviewPayload.still(demo, limited: false).presentation()
            }
            guard !Task.isCancelled, previewOperation == operation, self.offer == offer,
                  scene == .active else { return }
            picture = shown
            if shown.isAnimated && !reduceMotion { playingSince = .now }
        } catch {
            if !Task.isCancelled, previewOperation == operation, self.offer == offer {
                failed = true
                failureLog = .init(.picturePreview, error: error)
            }
        }
    }
}

@MainActor
private struct MemberPicker: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Binding var chosen: [String]
    @Binding var everyone: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 50
    @State private var fetching = false
    @State private var failed = false
    @State private var refreshed = false

    private var visible: Bool { scene == .active && (workspace.map { $0.phase == .connected && $0.inbox === store } ?? true) }
    private var offersEveryone: Bool { refreshed && store.canOfferMentionEveryone(in: chat.id) }

    var body: some View {
        NavigationStack {
            List {
                if !visible {
                    ContentUnavailableView("账户已断开", systemImage: "lock")
                } else {
                    let members = store.mentionChoices(chat.id)
                    let matches = store.matchingGroupMembers(members, query: query)
                    if workspace != nil && GroupCreationDraft.validRoom(chat.id) {
                        Section {
                            if offersEveryone {
                                Button {
                                    everyone.toggle()
                                    if everyone { chosen = [] }
                                } label: {
                                    HStack {
                                        Label(String(localized: "group.mention.everyone", defaultValue: "@所有人"), systemImage: "person.3")
                                        Spacer()
                                        if everyone { Image(systemName: "checkmark.circle.fill").accessibilityHidden(true) }
                                    }
                                }
                                .accessibilityValue(everyone ? String(localized: "已选") : String(localized: "未选"))
                            } else if fetching {
                                ProgressView("正在核验群权限")
                            } else if failed {
                                Button("重新核验群权限") { Task { await refresh() } }
                            } else {
                                Label("当前无法使用 @所有人", systemImage: "lock").foregroundStyle(.secondary)
                            }
                        } footer: {
                            Text("仅群主或管理员可使用。不能与单个成员一起选择，发送前需再次确认。")
                        }
                    }
                    if members.isEmpty {
                        ContentUnavailableView("暂无已核实的群成员", systemImage: "person.2",
                                               description: Text("更新群成员名单后再选择。"))
                        if workspace != nil {
                            Button {
                                Task { await refresh() }
                            } label: {
                                if fetching { ProgressView("正在更新群成员") }
                                else { Label("更新群成员", systemImage: "arrow.clockwise") }
                            }
                            .disabled(fetching)
                            if failed { Text("未能更新，未变更当前选择").foregroundStyle(.secondary) }
                        }
                    } else {
                        if matches.isEmpty {
                            ContentUnavailableView("没有匹配的群成员", systemImage: "magnifyingglass",
                                                   description: Text("试试群昵称、好友备注、昵称或账号。"))
                        }
                        ForEach(matches.prefix(limit)) { member in
                            Button {
                                guard visible, !everyone, store.permitsMentions([member.id], in: chat.id) else { return }
                                if let index = chosen.firstIndex(of: member.id) { chosen.remove(at: index) }
                                else if chosen.count < 128 { chosen.append(member.id) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(member.displayName).foregroundStyle(.primary)
                                        let details = store.memberSearchDetails(member)
                                        if !details.isEmpty {
                                            Text(verbatim: details.joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        if member.displayName != member.id { Text(member.id).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                    Image(systemName: chosen.contains(member.id) ? "checkmark.circle.fill" : "circle")
                                        .accessibilityHidden(true)
                                }.frame(minHeight: 44)
                            }
                            .accessibilityValue(chosen.contains(member.id) ? String(localized: "已选") : String(localized: "未选"))
                            .disabled(everyone)
                        }
                        if matches.count > limit { Button("显示更多成员") { limit += 50 } }
                    }
                }
            }
            .navigationTitle("提及群成员")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "群昵称、备注或账号")
            .onChange(of: query) { limit = 50 }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(everyone ? String(localized: "完成（所有人）") : (chosen.isEmpty ? String(localized: "完成") : String(localized: "group.mention.done", defaultValue: "完成（\(chosen.count)）"))) { dismiss() }
                }
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        guard visible, let workspace, !fetching, !Task.isCancelled else { return }
        fetching = true
        defer { fetching = false }
        refreshed = await workspace.refreshRoster(chat.id)
        guard !Task.isCancelled, visible else { return }
        failed = !refreshed
        if !offersEveryone { everyone = false }
    }
}

private struct QuotedMediaSelection: Identifiable {
    let key: MessageKey
    let image: Bool
    var id: MessageKey { key }
}

private struct QuotedContext: View {
    let preview: DemoStore.QuotePreview
    let reveal: (String) -> Void

    var body: some View {
        switch preview {
        case .available(let id, let text):
            Button { reveal(id) } label: {
                chip("引用原消息", text: text, symbol: "quote.bubble", link: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint("定位到此会话中的原消息")
        case .embedded(let excerpt, let localID):
            if let localID {
                Button { reveal(localID) } label: {
                    chip("引用片段", text: excerpt.label, symbol: "quote.bubble", link: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint("定位到此会话中的原消息")
            } else {
                chip("引用片段 · 原消息不在本机", text: excerpt.label, symbol: "quote.bubble", link: false)
            }
        case .recalled:
            chip("引用", text: "原消息已撤回", symbol: "arrow.uturn.backward", link: false)
        case .unverified:
            chip("引用", text: "暂无法核实原消息状态", symbol: "quote.bubble", link: false)
        case .missing:
            chip("引用", text: "原消息不在本机", symbol: "quote.bubble", link: false)
        }
    }

    private func chip(_ title: String, text: String, symbol: String, link: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2.weight(.semibold))
                Text(verbatim: WeChatEmojiDisplay.bundled.render(text))
                    .font(.footnote)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if link {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .frame(minHeight: link ? 44 : 34)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }
}
