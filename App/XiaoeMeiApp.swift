import AppIntents
import ChatCore
import Contacts
import CoreSpotlight
import HealthKit
import Intents
import Photos
import Speech
import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications
#if canImport(WidgetKit)
import WidgetKit
#endif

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

    init() {
        PrivateThread.clearTemporary()
        XiaoeMeiSharedBridge.pruneStaleShareImages()
    }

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
            .dynamicTypeSize(CareModePreferences.shared.effectiveDynamicTypeSize ?? .large)
            .overlay { FloatingTaskOverlayView(workspace: native) }
            .overlay { GlobalTingMiniPlayerOverlay(workspace: native, store: native?.inbox ?? store) }
            .overlay { AppLockOverlayView() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    AppLockManager.shared.lockIfEnabled()
                }
            }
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
            .onOpenURL { url in
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                if let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                   let peer = SpotlightConversationIndexer.peerID(from: identifier) {
                    XiaoeMeiDeepLinkRouter.shared.openPeer(peer)
                }
            }
            .task(id: scenePhase) {
                guard !Self.offlineUITest, scenePhase == .active else { return }
                FocusModeSyncManager.shared.refreshStatus()
                if let native, native.phase == .connected {
                    await WeRunHealthKitManager.shared.autoSyncIfNeeded(workspace: native)
                }
                syncSpotlightAndWidgetSnapshot()
            }
            .onChange(of: badgeValue) { _, _ in
                syncSpotlightAndWidgetSnapshot()
            }
            .onChange(of: WeRunHealthKitManager.shared.todaySteps) { _, _ in
                syncSpotlightAndWidgetSnapshot()
            }
            .onChange(of: native?.inbox?.chats.count) { _, _ in
                syncSpotlightAndWidgetSnapshot()
            }
    }

    private func syncSpotlightAndWidgetSnapshot() {
        let activeStore = native?.inbox ?? store
        let account = native?.account ?? "offline"
        let steps = WeRunHealthKitManager.shared.todaySteps
        let unreadTotal = badgeValue ?? activeStore.unreadCount
        XiaoeMeiSharedBridge.syncWidgetSnapshot(
            store: activeStore,
            account: account,
            totalUnread: unreadTotal,
            todaySteps: Int(steps)
        )
        SpotlightConversationIndexer.shared.scheduleIndex(store: activeStore, account: account)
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

enum InboxToolSheet: String, Identifiable {
    case scanner, personalQR, newChat
    var id: String { rawValue }
}

@MainActor
private struct SettingsTabView: View {
    let store: DemoStore
    let native: NativeWorkspace?
    let liveInbox: DemoStore?
    let currentLiveInbox: () -> DemoStore?
    let directAccounts: [DirectPhoneAccountEntry]
    let configureDirect: () -> Void
    let selectDirect: (String, NativeWorkspace) -> Void
    let removeDirect: () -> Void
    let renameDirect: (DirectPhoneAccountEntry, String, NativeWorkspace) throws -> Void
    let openVerifiedInbox: (NativeWorkspace) -> Void
    @Binding var appearance: AppAppearance
    @Binding var language: AppLanguage
    @State private var failedNoticeSetting = false
    @State private var showSettingsSearch = false

    var body: some View {
        Group {
            Form {
                Section {
                    Button {
                        showSettingsSearch = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            Text(AppLanguage.text("搜索设置、功能或工具…"))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                SettingsPreferencesSection(appearance: $appearance, language: $language, store: liveInbox ?? store, native: native)
                SettingsAccountSection(
                    store: liveInbox ?? store,
                    native: native,
                    directAccounts: directAccounts,
                    configureDirect: configureDirect,
                    selectDirect: selectDirect,
                    removeDirect: removeDirect,
                    renameDirect: renameDirect,
                    openVerifiedInbox: openVerifiedInbox
                )
                if let native {
                    SettingsStorageSection(native: native, liveInbox: liveInbox)
                }
                SettingsNotificationSection(
                    native: native,
                    liveInbox: liveInbox,
                    currentLiveInbox: currentLiveInbox,
                    failedNoticeSetting: $failedNoticeSetting
                )
                SettingsPrivacyAndSupportSection(native: native, store: liveInbox ?? store)
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSearch = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel(AppLanguage.text("搜索设置"))
                }
            }
            .sheet(isPresented: $showSettingsSearch) {
                SettingsSearchSheet(
                    store: liveInbox ?? store,
                    native: native,
                    liveInbox: liveInbox,
                    appearance: $appearance,
                    language: $language
                )
            }
            .alert("未能保存提醒设置", isPresented: $failedNoticeSetting) {
                Button("好", role: .cancel) {}
            }
        }
    }
}

@MainActor
private struct SettingsPreferencesSection: View {
    @Binding var appearance: AppAppearance
    @Binding var language: AppLanguage
    let store: DemoStore
    let native: NativeWorkspace?

    var body: some View {
        Section("偏好设置") {
            Picker(selection: $language) {
                ForEach(AppLanguage.allCases) { option in
                    Text(option.label).tag(option)
                }
            } label: {
                Label("语言", systemImage: "globe")
            }
            NavigationLink {
                SettingTranslateLanguageView()
            } label: {
                LabeledContent {
                    Text(TranslateLanguagePreferences.shared.currentSummaryLabel)
                } label: {
                    Label(AppLanguage.text("翻译语言"), systemImage: "character.bubble")
                }
            }
            NavigationLink {
                AppAppearancePanel(selection: $appearance, workspace: native, store: store)
            } label: {
                LabeledContent { Text(appearance.title) } label: {
                    Label("外观", systemImage: "circle.lefthalf.filled")
                }
            }
            NavigationLink {
                CareQuickCallSheet(workspace: native, store: store)
            } label: {
                Label(AppLanguage.text("关怀一键通话"), systemImage: "phone.circle")
            }
            NavigationLink {
                HearingAidAssistantSheet()
            } label: {
                Label(AppLanguage.text("无障碍 · 听障助听模式"), systemImage: "ear.and.waveform")
            }
            NavigationLink {
                PrivacyAndDisplaySettingsPanel(store: store, workspace: native)
            } label: {
                Label(AppLanguage.text("朋友权限与隐私"), systemImage: "hand.raised")
            }
            NavigationLink {
                ChatMigrationPanel(store: store, workspace: native)
            } label: {
                Label(AppLanguage.text("聊天记录迁移"), systemImage: "externaldrive.badge.timemachine")
            }
        }
    }
}

@MainActor
private struct SettingsAccountSection: View {
    let store: DemoStore
    let native: NativeWorkspace?
    let directAccounts: [DirectPhoneAccountEntry]
    let configureDirect: () -> Void
    let selectDirect: (String, NativeWorkspace) -> Void
    let removeDirect: () -> Void
    let renameDirect: (DirectPhoneAccountEntry, String, NativeWorkspace) throws -> Void
    let openVerifiedInbox: (NativeWorkspace) -> Void
    @State private var confirmRemoveDirect = false

    var body: some View {
        Section("账号与连接") {
            if let native {
                NavigationLink {
                    AuthorizedSessionPanel(workspace: native) { openVerifiedInbox(native) }
                } label: {
                    LabeledContent("授权连接", value: native.phase == .connected && native.connectionTitle == native.phase.title
                        ? native.accountDisplayName : native.connectionTitle)
                }
                NavigationLink {
                    OnlineDevicesPanel(workspace: native, store: store)
                } label: {
                    Label(AppLanguage.text("多端在线设备"), systemImage: "laptopcomputer.and.iphone")
                }
                NavigationLink {
                    MassSendAssistantView(workspace: native, store: store)
                } label: {
                    Label(AppLanguage.text("群发助手"), systemImage: "megaphone")
                }
                NavigationLink {
                    HiddenConversationsManagerSheet(workspace: native, store: store)
                } label: {
                    Label(AppLanguage.text("隐藏会话管理"), systemImage: "eye.slash")
                }
                NavigationLink {
                    QuickReplyManagerSheet()
                } label: {
                    Label(AppLanguage.text("快捷回复管理"), systemImage: "text.bubble")
                }
                NavigationLink {
                    MyInvoiceTitlesPanel(workspace: native)
                } label: {
                    Label(AppLanguage.text("发票抬头"), systemImage: "doc.text")
                }
                NavigationLink {
                    InactiveContactsCleanupSheet(workspace: native, store: store)
                } label: {
                    Label(AppLanguage.text("不常联系朋友清理"), systemImage: "person.crop.circle.badge.minus")
                }
                NavigationLink {
                    MobileContactsMatchSheet(workspace: native, store: store)
                } label: {
                    Label(AppLanguage.text("手机通讯录匹配"), systemImage: "person.2.crop.square.stack")
                }
                if native.isPhoneDirectSetup {
                    NavigationLink {
                        DirectPhoneAccountsPanel(workspace: native, accounts: directAccounts,
                                                 add: configureDirect, select: { selectDirect($0, native) },
                                                 rename: { try renameDirect($0, $1, native) })
                    } label: {
                        LabeledContent("直连账号", value: AppLanguage.text("auth.accounts.count", defaultValue: "\(directAccounts.count) 个"))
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
                Button(action: configureDirect) {
                    Label("配置 iPhone 直连", systemImage: "iphone.radiowaves.left.and.right")
                }
            }
            DisclosureGroup {
                WCPaySignKeySettingsRow()
            } label: {
                Label(AppLanguage.text("支付签名密钥"), systemImage: "key")
            }
        }
    }
}

@MainActor
private struct SettingsStorageSection: View {
    let native: NativeWorkspace
    let liveInbox: DemoStore?
    @State private var showDeepCleaner = false

    var body: some View {
        Section("存储与媒体") {
            NavigationLink {
                MediaDownloadSettings(workspace: native)
            } label: {
                LabeledContent {
                    Text(native.mediaPolicy.mode.title)
                } label: {
                    Label("自动下载媒体", systemImage: "arrow.down.circle")
                }
            }
            if let inbox = liveInbox {
                NavigationLink {
                    LocalStorageSettings(store: inbox, workspace: native)
                        .id(ObjectIdentifier(inbox))
                } label: {
                    Label("本机存储", systemImage: "internaldrive")
                }
                Button {
                    showDeepCleaner = true
                } label: {
                    Label(AppLanguage.text("深度清理 · 按聊天管理媒体"), systemImage: "sparkles")
                }
                NavigationLink {
                    LocalTaskCenter(store: inbox, workspace: native, downloadsOnly: true) { chat, key in
                        Conversation(chat: chat, store: inbox, native: native, initialSearchTarget: key)
                    }
                    .id(ObjectIdentifier(inbox))
                } label: {
                    Label("下载中心", systemImage: "arrow.down.doc")
                }
            } else {
                LabeledContent("本机存储", value: "连接后可用")
                Button {
                    showDeepCleaner = true
                } label: {
                    Label(AppLanguage.text("深度清理 · 按聊天管理媒体"), systemImage: "sparkles")
                }
            }
        }
        .sheet(isPresented: $showDeepCleaner) {
            DeepStorageCleanerSheet(native: native, liveInbox: liveInbox)
        }
    }
}

@MainActor
private struct SettingsNotificationSection: View {
    let native: NativeWorkspace?
    let liveInbox: DemoStore?
    let currentLiveInbox: () -> DemoStore?
    @Binding var failedNoticeSetting: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var requestingBadgePermission = false
    @State private var badgePermissionDenied = false

    private func updateHomeBadge(_ enabled: Bool, in inbox: DemoStore) {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              let native, currentLiveInbox() === inbox, let lease = native.connectedInboxLease(store: inbox) else { return }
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
                  currentLiveInbox() === inbox, native.connectedInboxLease(store: inbox) == lease else { return }
            guard access?.badge == true else { badgePermissionDenied = true; return }
            failedNoticeSetting = !inbox.setHomeUnreadBadge(true)
        }
    }

    private func requestMessageNotificationPermissions() {
        Task { _ = try? await MessageNotificationAccess.read(requestIfEligible: true) }
    }

    var body: some View {
        Section {
            NavigationLink {
                MessageNotificationSettingsPanel()
            } label: {
                Label("系统通知", systemImage: "bell.badge")
            }
            NavigationLink {
                MsgRemindCenterPanel(workspace: native)
            } label: {
                Label(AppLanguage.text("消息稍后提醒"), systemImage: "alarm")
            }
            if let native {
                NavigationLink {
                    ScheduleRemindersCenterSheet(workspace: native)
                } label: {
                    Label(AppLanguage.text("日程管理与强提醒"), systemImage: "calendar.badge.clock")
                }
            }
            NavigationLink {
                RingBackHubPanel(workspace: native, store: liveInbox)
            } label: {
                Label(AppLanguage.text("来电铃声"), systemImage: "music.note")
            }
            Toggle(AppLanguage.text("通话原生系统界面 (CallKit)"), systemImage: "phone.badge.waveform", isOn: Binding(
                get: { LocalCallKitCoordinator.shared.enabled },
                set: { LocalCallKitCoordinator.shared.enabled = $0 }
            ))
            Toggle(AppLanguage.text("跟随系统专注模式自动静音"), systemImage: "moon.circle", isOn: Binding(
                get: { FocusModeSyncManager.shared.followFocusModeEnabled },
                set: { enabled in
                    FocusModeSyncManager.shared.followFocusModeEnabled = enabled
                    if enabled {
                        FocusModeSyncManager.shared.requestAuthorization()
                    }
                }
            ))
            if FocusModeSyncManager.shared.followFocusModeEnabled {
                HStack {
                    Text(FocusModeSyncManager.shared.statusSummary)
                        .font(.caption)
                        .foregroundStyle(FocusModeSyncManager.shared.isSystemFocused ? .orange : .secondary)
                    Spacer()
                    if FocusModeSyncManager.shared.authorizationStatus != .authorized {
                        Button(AppLanguage.text("授权读取")) {
                            FocusModeSyncManager.shared.requestAuthorization()
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }
            if let inbox = liveInbox {
                Toggle("新消息提醒", isOn: Binding(get: {
                    inbox.foregroundChatAlertsEnabled
                }, set: { enabled in
                    guard scenePhase == .active, currentLiveInbox() === inbox else { return }
                    failedNoticeSetting = !inbox.setForegroundChatAlerts(enabled)
                    if enabled && !failedNoticeSetting { requestMessageNotificationPermissions() }
                    if !enabled && !inbox.foregroundChatAlertsEnabled { native?.dismissForegroundChatNotice() }
                }))
                Toggle("消息提示音", systemImage: "speaker.wave.2", isOn: Binding(get: {
                    inbox.foregroundChatSoundEnabled
                }, set: { enabled in
                    guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
                          currentLiveInbox() === inbox else { return }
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
                          currentLiveInbox() === inbox else { return }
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
}

@MainActor
private struct RootView: View {
    private enum WorkspaceTab: Hashable { case messages, contacts, discover, bili, me }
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
    @State private var confirmRefreshDirect = false
    @State private var callConfirmation: CallConfirmation?
    @State private var confirmCallAction = false
    @State private var conferenceChatRoute: ConferenceChatRoute?
    @State private var conferenceConfirmation: ForegroundCallNotices.Conference?
    @State private var confirmConference = false
    @State private var groupVoiceInviteRoute: GroupVoiceInviteRoute?
    @State private var rosterRoute: CallRosterRoute?
    @State private var videoPresentation = VideoCallPresentation()
    @State private var voiceMinimizedCallID: String?
    @State private var incomingMinimizedCallID: String?
    @State private var messageNoticeRoute: MessageNoticeRoute?
    @State private var quickReplyRoute: QuickReplyRoute?
    @State private var deepLinkRouter = XiaoeMeiDeepLinkRouter.shared
    @State private var deepLinkSheet: DeepLinkDestination?
    @State private var deepLinkChatRoute: DeepLinkChatRoute?

    private struct DeepLinkChatRoute: Identifiable {
        let id: String
        let inbox: ObjectIdentifier
    }

    private enum DeepLinkDestination: Identifiable {
        case scan, myQR, weRun, ting, desktop, share(ShareIntakePayload)
        var id: String {
            switch self {
            case .scan: return "scan"
            case .myQR: return "myQR"
            case .weRun: return "weRun"
            case .ting: return "ting"
            case .desktop: return "desktop"
            case .share(let payload): return "share-\(payload.id.uuidString)"
            }
        }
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
        guard let native, let call = native.voiceDisplay, call.video, !call.switchedToVoiceOnly, call.phase == .ready,
              scenePhase == .active || native.pictureInPictureCallID == call.id ||
                native.backgroundPictureInPictureCallID == call.id else { return nil }
        return call.id
    }

    private var videoLayout: VideoCallPresentation.Mode {
        videoPresentation.layout(for: presentedVideoID)
    }

    private var showsFullscreenVoiceCall: Bool {
        guard scenePhase == .active, let call = native?.voiceDisplay,
              presentedVideoID == nil else { return false }
        return voiceMinimizedCallID != call.id
    }

    private var showsFloatingVoicePill: Bool {
        guard scenePhase == .active, let call = native?.voiceDisplay,
              presentedVideoID == nil else { return false }
        return voiceMinimizedCallID == call.id
    }

    private var showsFullscreenIncomingCall: Bool {
        guard scenePhase == .active, let native,
              native.voiceDisplay == nil,
              let notice = native.incomingCallNotice else { return false }
        return incomingMinimizedCallID != notice.id
    }

    private var hidesBackgroundWorkspace: Bool {
        videoLayout == .fullscreen || showsFullscreenVoiceCall || showsFullscreenIncomingCall
    }

    private var rosterCallID: String? {
        guard scenePhase == .active, let call = native?.voiceDisplay,
              call.phase == .ready || call.phase == .ringing else { return nil }
        return call.id
    }

    var body: some View {
        workspaceTabs
            .allowsHitTesting(!hidesBackgroundWorkspace)
            .accessibilityHidden(hidesBackgroundWorkspace)
            .overlay(alignment: .top) {
                ForcePushBannerOverlay { peer in
                    openPeerConversation(peer)
                }
            }
            .overlay(alignment: .bottomTrailing) { videoPresentationOverlay }
            .overlay { fullscreenVoiceAndIncomingOverlay }
            .onChange(of: presentedVideoID, initial: true) { _, current in
                videoPresentation.observe(current)
                if let current, voiceMinimizedCallID != current {
                    videoPresentation.select(.fullscreen, for: current, currentID: current)
                }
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
            .task(id: native?.phase) {
                if let native, native.phase == .connected {
                    await ForcePushStore.shared.refreshFromServer(workspace: native)
                }
            }
            .onChange(of: native?.foregroundChatNotice?.id) { _, _ in
                guard !FocusModeSyncManager.shared.shouldSilenceNotifications,
                      let native,
                      let notice = native.foregroundChatNotice,
                      let (inbox, chat, key) = native.foregroundChatNoticeTarget(notice) else { return }
                let preview = inbox.localReadMessage(key, thread: key.threadID)
                    .map { inbox.sessionPreviewText(for: $0, in: chat) } ?? AppLanguage.text("发来一条新消息")
                ForcePushStore.shared.triggerIfActive(
                    for: chat.id,
                    senderName: inbox.currentTitle(chat),
                    preview: preview
                )
            }
            .onChange(of: deepLinkRouter.pendingURL, initial: true) { _, url in
                guard let url else { return }
                deepLinkRouter.pendingURL = nil
                handleDeepLink(url)
            }
            .onChange(of: deepLinkRouter.pendingPeerID, initial: true) { _, peer in
                guard let peer else { return }
                deepLinkRouter.pendingPeerID = nil
                openPeerConversation(peer)
            }
            .sheet(item: $deepLinkChatRoute) { route in
                let targetStore = (liveInbox.map { ObjectIdentifier($0) == route.inbox ? $0 : nil } ?? nil) ?? store
                let chat = targetStore.chats.first(where: { $0.id == route.id })
                    ?? Chat(id: route.id, title: route.id, symbol: route.id.hasSuffix("@chatroom") ? "person.2.fill" : "person.fill", tint: 0, group: route.id.hasSuffix("@chatroom"))
                NavigationStack {
                    Conversation(chat: chat, store: targetStore, native: native)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(AppLanguage.text("关闭")) { deepLinkChatRoute = nil }
                            }
                        }
                }
            }
            .sheet(item: $deepLinkSheet) { destination in
                switch destination {
                case .scan:
                    UniversalQRScannerSheet(workspace: native, store: liveInbox ?? store)
                case .myQR:
                    PersonalQRCodeSheet(workspace: native)
                case .weRun:
                    NavigationStack {
                        CardAndWeRunPanel(store: liveInbox ?? store, workspace: native, initialSection: .werun, lockSection: true)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(AppLanguage.text("关闭")) { deepLinkSheet = nil }
                                }
                            }
                    }
                case .ting:
                    NavigationStack {
                        TingAudioHubPanel(workspace: native, store: liveInbox ?? store)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(AppLanguage.text("关闭")) { deepLinkSheet = nil }
                                }
                            }
                    }
                case .desktop:
                    if let native {
                        MiniProgramDesktopDrawerView(workspace: native)
                    } else {
                        ContentUnavailableView(AppLanguage.text("连接微信账号后可用"), systemImage: "app.dashed")
                    }
                case .share(let payload):
                    ShareExtensionIntakeSheet(
                        payload: payload,
                        workspace: native,
                        store: liveInbox ?? store,
                        onOpenPeer: { peer in
                            deepLinkSheet = nil
                            openPeerConversation(peer)
                        }
                    )
                }
            }
    }

    private func openPeerConversation(_ peerID: String) {
        let trimmed = peerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        HiddenConversationsStore.shared.unhideIfNeeded(for: trimmed)
        selectedWorkspaceTab = .messages
        let targetStore = liveInbox ?? store
        deepLinkChatRoute = DeepLinkChatRoute(id: trimmed, inbox: ObjectIdentifier(targetStore))
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "xiaomei" else { return }
        let host = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        switch host {
        case "scan":
            deepLinkSheet = .scan
        case "myqr":
            deepLinkSheet = .myQR
        case "werun":
            deepLinkSheet = .weRun
        case "ting":
            deepLinkSheet = .ting
        case "desktop":
            deepLinkSheet = .desktop
        case "chat":
            if let peer = queryItems["id"], !peer.isEmpty {
                openPeerConversation(peer)
            }
        case "share":
            let payload = XiaoeMeiSharedBridge.resolveSharePayload(queryItems: queryItems)
            deepLinkSheet = .share(payload)
        default:
            break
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
            if let inbox = native.messageInboxForDisplay ?? (showingMessages ? nil : liveInbox) {
                NavigationStack { content(inbox, native) }
                    .id(ObjectIdentifier(inbox))
            } else if native.hasRetainedAuthorization && accountEntry != .inboxUnavailable {
                NavigationStack {
                    List { EmptyView() }
                        .navigationTitle(native.directNetworkAvailable == false
                            ? AppLanguage.text("离线")
                            : AppLanguage.text("正在重连"))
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

    private func inviteToActiveGroup(_ call: VoiceCallDisplay, native: NativeWorkspace) {
        guard native.voiceDisplay?.id == call.id, let chat = native.groupVoiceInviteChat, let inbox = native.inbox else { return }
        groupVoiceInviteRoute = .init(id: call.id, room: chat.id, inbox: ObjectIdentifier(inbox))
    }

    private func openCallRoster(_ id: String) {
        guard rosterCallID == id else { return }
        rosterRoute = .init(id: id)
    }

    @ViewBuilder
    private var fullscreenVoiceAndIncomingOverlay: some View {
        if let native {
            if showsFullscreenVoiceCall, let call = native.voiceDisplay {
                WeChatVoiceCallView(
                    native: native,
                    call: call,
                    minimize: { voiceMinimizedCallID = call.id },
                    roster: rosterCallID == call.id ? { openCallRoster(call.id) } : nil,
                    invite: native.groupVoiceInviteChat != nil ? { inviteToActiveGroup(call, native: native) } : nil
                )
                .transition(.opacity)
                .zIndex(50)
            } else if showsFloatingVoicePill, let call = native.voiceDisplay {
                WeChatFloatingVoicePill(call: call) {
                    voiceMinimizedCallID = nil
                }
                .zIndex(45)
            } else if showsFullscreenIncomingCall, let notice = native.incomingCallNotice {
                WeChatIncomingCallView(
                    native: native,
                    notice: notice,
                    callerName: native.incomingCallName(notice),
                    minimize: { incomingMinimizedCallID = notice.id },
                    onAnswer: { answerIncomingDirectly(notice, native: native, preferVoiceOnly: false) },
                    onAnswerVoiceOnly: { answerIncomingDirectly(notice, native: native, preferVoiceOnly: true) },
                    onDecline: {
                        Task { await native.declineIncomingCall(notice) }
                    }
                )
                .transition(.opacity)
                .zIndex(55)
            }
        }
    }

    private func answerIncomingDirectly(_ notice: ForegroundCallNotices.Notice, native: NativeWorkspace, preferVoiceOnly: Bool) {
        if native.callMicAllowed {
            native.answerIncomingVoice(notice, preferVoiceOnly: preferVoiceOnly)
            return
        }
        Task {
            await native.prepareCallMicrophone()
            if native.callMicAllowed {
                native.answerIncomingVoice(notice, preferVoiceOnly: preferVoiceOnly)
            } else {
                native.callActionNotice = AppLanguage.text("请先在系统设置允许使用麦克风。")
            }
        }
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
                    invite: native.groupVoiceInviteChat != nil ? { inviteToActiveGroup(call, native: native) } : nil,
                    onSwitchCamera: native.switchCallCamera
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
            .tabItem { Label("微信", systemImage: "bubble.left.and.bubble.right") }
            .badge(accountEntry == .offlineDemo ? store.unreadCount : native?.messageInboxForDisplay?.unreadCount ?? 0)
            .tag(WorkspaceTab.messages)

            accountTab(title: "通讯录", symbol: "person.2") { inbox, workspace in
                ContactsDirectory(store: inbox, workspace: workspace)
            }
            .tabItem { Label("通讯录", systemImage: "person.2") }
            .tag(WorkspaceTab.contacts)

            accountTab(title: "发现", symbol: "safari") { inbox, workspace in
                DiscoverTabView(store: inbox, native: workspace)
            }
            .tabItem { Label("发现", systemImage: "safari") }
            .badge(
                (native?.momentsFeed.interactionsState.unreadIds.count ?? 0) > 0
                    ? Text("\(native?.momentsFeed.interactionsState.unreadIds.count ?? 0)")
                    : (native?.momentsFeed.hasUnreadFriendFeed == true ? Text("•") : nil)
            )
            .tag(WorkspaceTab.discover)

            PiliPlusTabView(store: liveInbox ?? store, workspace: native)
                .tabItem { Label("PiliPlus", systemImage: "play.tv") }
                .tag(WorkspaceTab.bili)

            MeTabView(
                store: store,
                native: native,
                liveInbox: liveInbox,
                settings: SettingsTabView(
                    store: store,
                    native: native,
                    liveInbox: liveInbox,
                    currentLiveInbox: { liveInbox },
                    directAccounts: directAccounts,
                    configureDirect: configureDirect,
                    selectDirect: selectDirect,
                    removeDirect: removeDirect,
                    renameDirect: renameDirect,
                    openVerifiedInbox: openVerifiedInbox,
                    appearance: $appearance,
                    language: $language
                )
            )
            .tabItem { Label("我", systemImage: "person") }
            .badge(native?.cloudFavoritesHint == nil ? nil : Text("新"))
            .tag(WorkspaceTab.me)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let native {
                VStack(spacing: 4) {
                    if let display = native.voiceDisplay {
                        if display.id == presentedVideoID, videoLayout == .docked {
                            if display.conference {
                                ConferenceVideoStage(receiver: native.callVideoReceiver, playing: native.callHasPicture,
                                    rotated: native.callVideoRotated, choices: native.conferenceVideoChoices,
                                    selected: native.conferenceVideoFocus, unavailable: native.conferenceVideoUnavailable,
                                    select: native.focusConferenceVideo, camera: native.callCameraStatus,
                                    preview: native.callCameraPreview, toggleCamera: native.toggleCallCamera,
                                    onSwitchCamera: native.switchCallCamera)
                                .overlay(alignment: .topLeading) { inlineVideoControls(display.id) }
                            } else {
                                LiveVideoStage(receiver: native.callVideoReceiver,
                                               playing: native.callHasPicture, rotated: native.callVideoRotated,
                                               camera: native.callCameraStatus, preview: native.callCameraPreview,
                                               toggleCamera: native.toggleCallCamera,
                                               onSwitchCamera: native.switchCallCamera)
                                .overlay(alignment: .topLeading) { inlineVideoControls(display.id) }
                            }
                            LiveVoiceBar(call: display, mute: native.toggleVoiceMute, end: native.endIncomingVoice,
                                playback: { native.toggleCallPlayback(for: display.id) },
                                roster: rosterCallID == display.id ? { openCallRoster(display.id) } : nil,
                                invite: native.groupVoiceInviteChat == nil ? nil : {
                                    inviteToActiveGroup(display, native: native)
                                },
                                speaker: { native.toggleCallSpeaker(for: display.id) })
                        }
                    } else if let notice = native.incomingCallNotice, incomingMinimizedCallID == notice.id {
                        IncomingCallBanner(
                            name: native.incomingCallName(notice),
                            video: notice.video,
                            ringtoneTitle: native.activeCallRingtone.map {
                                $0.author.isEmpty ? $0.title : "\($0.title) - \($0.author)"
                            },
                            expand: { incomingMinimizedCallID = nil },
                            answer: notice.canAnswer && native.voiceAnswerConfigured &&
                                native.decliningCall == nil ? {
                                    answerIncomingDirectly(notice, native: native, preferVoiceOnly: false)
                                } : nil,
                            decline: notice.canDecline && native.decliningCall == nil ? {
                                Task { await native.declineIncomingCall(notice) }
                            } : nil
                        ) {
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
                    } else if let migration = native.incomingMobileMigration {
                        IncomingMobileMigrationBanner(
                            subtitle: native.incomingMobileMigrationTargetLabel(migration),
                            phoneIP: migration.phoneIp,
                            accept: { native.acceptIncomingMobileMigration(migration) },
                            decline: { Task { await native.declineIncomingMobileMigration(migration) } },
                            hide: { native.hideIncomingMobileMigrationNotice(migration.id) }
                        )
                    } else if scenePhase == .active, !FocusModeSyncManager.shared.shouldSilenceNotifications,
                              let notice = native.foregroundChatNotice,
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
        .sheet(item: Binding(
            get: { native?.activeMobileMigrationSheet },
            set: { native?.activeMobileMigrationSheet = $0 }
        )) { event in
            NavigationStack {
                ChatMigrationPanel(store: native?.inbox, workspace: native, incomingMobileEvent: event)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(AppLanguage.text("关闭")) {
                                native?.activeMobileMigrationSheet = nil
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
            native?.incomingMobileMigration = nil
            native?.activeMobileMigrationSheet = nil
        }
        .onChange(of: native?.voiceDisplay?.id) { _, id in
            if groupVoiceInviteRoute?.id != id { groupVoiceInviteRoute = nil }
            if voiceMinimizedCallID != id { voiceMinimizedCallID = nil }
        }
        .onChange(of: native?.incomingCallNotice?.id) { _, id in
            if incomingMinimizedCallID != id { incomingMinimizedCallID = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
            guard let raw = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            if raw == AVAudioSession.InterruptionType.began.rawValue {
                native?.pauseCallAudio(interruption: true)
            } else if raw == AVAudioSession.InterruptionType.ended.rawValue {
                let options = AVAudioSession.InterruptionOptions(rawValue: event.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                native?.resumeCallAudio(allowed: options.contains(.shouldResume))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            guard let raw = event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .oldDeviceUnavailable || reason == .newDeviceAvailable else { return }
            native?.pauseCallAudio(interruption: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
            native?.pauseCallAudio(interruption: false)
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
    @State private var unreadOnlyFilter = false
    @State private var pinBusyChatID: String?
    @State private var muteBusyChatID: String?
    @State private var pinNotice: String?
    @State private var confirmDeleteChat: Chat?
    @State private var deleteBusyChatID: String?
    @State private var deleteNotice: String?
    @State private var activeInboxSheet: InboxToolSheet?
    @State private var onlineBannerDevices: OnlineDevicesPayload?
    @State private var confirmMarkAllRead = false
    @State private var showMiniProgramDrawer = false
    @State private var showMiniProgramServiceBox = false
    @State private var servicePeerChat: Chat?
    @State private var reportChatTarget: Chat?
    @State private var showReportSheet = false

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
        let base = inboxBaseList(input: input, job: job)
        let searchable = applySearchAndRefreshModifiers(to: base)
        let synced = applySyncAndLifecycleModifiers(to: searchable, job: job)
        let alerted = applyAlertsAndDialogs(to: synced)
        return applyInboxSheets(to: alerted)
    }

    private func inboxBaseList(input: String, job: SearchJob?) -> some View {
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
                                                reconnecting: workspace?.messagesReconnecting == true,
                                                offline: workspace?.directNetworkAvailable == false &&
                                                    workspace?.hasRetainedAuthorization == true))
        .toolbar { inboxToolbarContent }
    }

    @ToolbarContentBuilder
    private var inboxToolbarContent: some ToolbarContent {
        if store.totalAnyUnreadCount > 0 {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    confirmMarkAllRead = true
                } label: {
                    Label(AppLanguage.text("全部已读"), systemImage: "checkmark.circle")
                }
                .accessibilityLabel(AppLanguage.text("一键全部已读"))
            }
        }
        if let workspace {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    PendingTransfersPanel(store: store, workspace: workspace)
                } label: {
                    Label("待处理转账", systemImage: "arrow.left.arrow.right.circle")
                }
                .disabled(workspace.inbox !== store || !store.hasOpenLiveInbox)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if store.totalAnyUnreadCount > 0 {
                        Button {
                            confirmMarkAllRead = true
                        } label: {
                            Label(AppLanguage.text("全部标为已读"), systemImage: "checkmark.circle")
                        }
                    }
                    Button {
                        DispatchQueue.main.async { activeInboxSheet = .scanner }
                    } label: {
                        Label(AppLanguage.text("扫一扫"), systemImage: "qrcode.viewfinder")
                    }
                    Button {
                        DispatchQueue.main.async { activeInboxSheet = .personalQR }
                    } label: {
                        Label(AppLanguage.text("我的二维码"), systemImage: "qrcode")
                    }
                    Button {
                        DispatchQueue.main.async { activeInboxSheet = .newChat }
                    } label: {
                        Label(AppLanguage.text("新建聊天"), systemImage: "square.and.pencil")
                    }
                    .disabled(workspace.connectedInboxLease(store: store) == nil)
                    Divider()
                    Button {
                        DispatchQueue.main.async { showMiniProgramDrawer = true }
                    } label: {
                        Label(AppLanguage.text("小程序桌面"), systemImage: "app.dashed")
                    }
                    Button {
                        DispatchQueue.main.async { showMiniProgramServiceBox = true }
                    } label: {
                        Label(AppLanguage.text("小程序客服"), systemImage: "headphones.circle")
                    }
                    Button {
                        DispatchQueue.main.async {
                            reportChatTarget = nil
                            showReportSheet = true
                        }
                    } label: {
                        Label(AppLanguage.text("投诉与举报"), systemImage: "exclamationmark.bubble")
                    }
                } label: {
                    Image(systemName: "plus.circle")
                }
            }
        }
    }

    private func applySearchAndRefreshModifiers<Content: View>(to content: Content) -> some View {
        content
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
                    await loadOnlineBanner()
                    await workspace.refreshPinnedStates(in: store, force: true)
                } else {
                    store.refresh()
                }
            }
    }

    private func applySyncAndLifecycleModifiers<Content: View>(to content: Content, job: SearchJob?) -> some View {
        content
            .confirmationDialog(
                AppLanguage.text("将全部未读会话标为已读？"),
                isPresented: $confirmMarkAllRead,
                titleVisibility: .visible
            ) {
                Button(AppLanguage.text("全部标为已读")) {
                    _ = store.markAllRead(queueSync: workspace != nil)
                    workspace?.wakeForegroundSync()
                }
                Button(AppLanguage.text("取消"), role: .cancel) {}
            }
            .task {
                workspace?.prioritizeDirectoryBusinessTypes(in: store)
                await loadMetadata()
                await loadOnlineBanner()
                await workspace?.refreshPinnedStates(in: store, force: false)
            }
            .onChange(of: workspace?.phase) { _, phase in
                Task {
                    await loadOnlineBanner()
                    if phase == .connected {
                        await workspace?.refreshPinnedStates(in: store, force: false)
                    }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active, let workspace, workspace.phase == .connected else { return }
                Task { await workspace.refreshPinnedStates(in: store, force: false) }
            }
            .onChange(of: workspace?.syncing ?? false) { _, isSyncing in
                guard !isSyncing, !store.pendingConversationMetadata().isEmpty else { return }
                workspace?.prioritizeDirectoryBusinessTypes(in: store)
                Task { await loadMetadata() }
            }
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

    private func applyAlertsAndDialogs<Content: View>(to content: Content) -> some View {
        let showPinNotice = Binding<Bool>(
            get: { pinNotice != nil },
            set: { if !$0 { pinNotice = nil } }
        )
        let showDeleteConfirm = Binding<Bool>(
            get: { confirmDeleteChat != nil },
            set: { if !$0 { confirmDeleteChat = nil } }
        )
        let showDeleteNotice = Binding<Bool>(
            get: { deleteNotice != nil },
            set: { if !$0 { deleteNotice = nil } }
        )
        let deleteTitle: String = confirmDeleteChat.map { "删除与「\(store.currentTitle($0))」的会话？" } ?? "删除会话？"
        return content
            .alert(
                AppLanguage.text("置顶状态"),
                isPresented: showPinNotice
            ) {
                Button(AppLanguage.text("知道了"), role: .cancel) { pinNotice = nil }
            } message: {
                Text(pinNotice ?? "")
            }
            .confirmationDialog(
                deleteTitle,
                isPresented: showDeleteConfirm,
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
                isPresented: showDeleteNotice
            ) {
                Button(AppLanguage.text("知道了"), role: .cancel) { deleteNotice = nil }
            } message: {
                Text(deleteNotice ?? "")
            }
    }

    private func applyInboxSheets<Content: View>(to content: Content) -> some View {
        content
            .sheet(item: $activeInboxSheet) { sheet in
                switch sheet {
                case .scanner:
                    UniversalQRScannerSheet(workspace: workspace, store: store)
                case .personalQR:
                    PersonalQRCodeSheet(workspace: workspace)
                case .newChat:
                    if let workspace {
                        NavigationStack {
                            NewConversationPanel(store: store, workspace: workspace)
                        }
                    }
                }
            }
            .sheet(isPresented: $showMiniProgramDrawer) {
                if let workspace {
                    MiniProgramDesktopDrawerView(workspace: workspace)
                }
            }
            .sheet(isPresented: $showMiniProgramServiceBox) {
                if let workspace {
                    MiniProgramServiceBoxView(workspace: workspace, store: store) { peer in
                        showMiniProgramServiceBox = false
                        servicePeerChat = store.chats.first(where: { $0.id == peer })
                            ?? Chat(id: peer, title: peer, symbol: "person.fill", tint: 0, group: false)
                    }
                }
            }
            .sheet(item: $servicePeerChat) { chat in
                NavigationStack {
                    Conversation(chat: chat, store: store, native: workspace)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(AppLanguage.text("关闭")) { servicePeerChat = nil }
                            }
                        }
                }
            }
            .sheet(isPresented: $showReportSheet) {
                ReportViolationSheet(
                    workspace: workspace,
                    targetTitle: reportChatTarget.map { store.currentTitle($0) },
                    targetID: reportChatTarget?.id
                )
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
           let diagnostic = workspace.receiveDiagnostic,
           !diagnostic.hasPrefix("SYNC-EMPTY"),
           !diagnostic.hasPrefix("SYNC-SAVED"),
           !diagnostic.hasPrefix("SYNC-REPLAY"),
           !diagnostic.hasPrefix("SYNC-MORE") {
            LabeledContent("诊断代码") { Text(verbatim: diagnostic).monospaced() }
                .font(.footnote)
        }
        filters(listing)
            .listRowSeparator(.hidden)
            .listRowInsets(.init(top: 3, leading: 16, bottom: 4, trailing: 8))
        if workspace != nil, categories.isEmpty {
            HStack(spacing: 10) {
                Button {
                    showMiniProgramDrawer = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "app.dashed")
                            .foregroundStyle(.purple)
                        Text(AppLanguage.text("小程序桌面"))
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    showMiniProgramServiceBox = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "headphones.circle")
                            .foregroundStyle(.teal)
                        Text(AppLanguage.text("小程序客服"))
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .listRowSeparator(.hidden)
            .listRowInsets(.init(top: 2, leading: 16, bottom: 4, trailing: 16))
        }
        if let devices = onlineBannerDevices?.devices, let primary = devices.first {
            NavigationLink {
                OnlineDevicesPanel(workspace: workspace, store: store)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    Text(primary.bannerTitle ?? AppLanguage.text("已登录 \(primary.deviceName)"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .listRowBackground(Color(.secondarySystemGroupedBackground).opacity(0.65))
        }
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
        if let workspace, listing.unclassifiedCount > 0,
           categories.isEmpty || !categories.isDisjoint(with: [.official, .service]) {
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

    @ViewBuilder
    private func conversationRows(_ listing: ConversationListing) -> some View {
        let nonHidden = listing.chats.filter { !HiddenConversationsStore.shared.isHidden($0.id) }
        let baseChats = unreadOnlyFilter ? nonHidden.filter { store.unread(in: $0.id) > 0 } : nonHidden
        let folded = baseChats.filter { store.isFolded($0.id) }
        let officialChats = categories.isEmpty ? baseChats.filter { store.conversationBox(for: $0.id) == .officialAccounts } : []
        let serviceChats = categories.isEmpty ? baseChats.filter { store.conversationBox(for: $0.id) == .serviceNotices } : []
        let foldOfficial = !officialChats.isEmpty && !(officialChats.count == 1 && officialChats[0].id == "brandsessionholder")
        let foldService = !serviceChats.isEmpty && !(serviceChats.count == 1 && (serviceChats[0].id == "notifymessage" || serviceChats[0].id == "notification_messages"))
        let officialAnchorID = foldOfficial ? officialChats.first?.id : nil
        let serviceAnchorID = foldService ? serviceChats.first?.id : nil
        // The listing already sorts pinned rows first and then by latest
        // message. Replace the first folded/boxed row in place instead of prepending.
        let hiddenIDs = Set(folded.map(\.id))
            .union(foldOfficial ? officialChats.map(\.id) : [])
            .union(foldService ? serviceChats.map(\.id) : [])
        let visibleChats = baseChats.filter {
            !hiddenIDs.contains($0.id) || $0.id == folded.first?.id || $0.id == officialAnchorID || $0.id == serviceAnchorID
        }
        ForEach(visibleChats) { chat in
            if chat.id == folded.first?.id {
                NavigationLink {
                    FoldedConversations(store: store, workspace: workspace, categories: categories)
                } label: {
                    FoldedSummaryRow(store: store, chat: chat, latest: listing.latest[chat.id],
                                     count: folded.count, unread: folded.reduce(0) { $0 + store.unread(in: $1.id) })
                }
            } else if chat.id == officialAnchorID {
                boxSummaryRowLink(.officialAccounts, chats: officialChats, latestByID: listing.latest)
            } else if chat.id == serviceAnchorID {
                boxSummaryRowLink(.serviceNotices, chats: serviceChats, latestByID: listing.latest)
            } else {
                ordinaryConversationRow(chat, listing: listing)
            }
        }
    }

    private func boxSummaryRowLink(_ box: ConversationBox, chats: [Chat], latestByID: [String: ChatMessage]) -> some View {
        let totalUnread = chats.reduce(0) { $0 + store.unread(in: $1.id) }
        return NavigationLink {
            ConversationBoxView(box: box, store: store, workspace: workspace, unreadOnly: unreadOnlyFilter)
        } label: {
            ConversationBoxSummaryRow(box: box, store: store, workspace: workspace, chats: chats, latestByID: latestByID)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if totalUnread > 0 {
                Button {
                    for chat in chats where store.unread(in: chat.id) > 0 {
                        store.markRead(chat.id, queueSync: workspace != nil)
                    }
                } label: {
                    Label(AppLanguage.text("全部标为已读"), systemImage: "checkmark.bubble")
                }
                .tint(.teal)
            }
        }
        .contextMenu {
            if totalUnread > 0 {
                Button {
                    for chat in chats where store.unread(in: chat.id) > 0 {
                        store.markRead(chat.id, queueSync: workspace != nil)
                    }
                } label: {
                    Label(AppLanguage.text("全部标为已读"), systemImage: "checkmark.bubble")
                }
            }
        }
    }

    private func ordinaryConversationRow(_ chat: Chat, listing: ConversationListing) -> some View {
        let unread = store.unread(in: chat.id)
        let pinned = store.isPinned(chat.id)
        let muted = store.isMuted(chat.id)
        return NavigationLink {
            Conversation(chat: chat, store: store, native: workspace)
        } label: {
            ChatRow(chat: chat, latest: listing.latest[chat.id], unread: unread,
                    pinned: pinned, muted: muted,
                    store: store, workspace: workspace)
        }
        .listRowBackground(pinned ? Color.secondary.opacity(0.06) : nil)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if unread > 0 {
                Button { store.markRead(chat.id, queueSync: workspace != nil) } label: {
                    Label(AppLanguage.text("标为已读"), systemImage: "checkmark.bubble")
                }
                .tint(.teal)
            } else {
                Button {
                    if store.markUnread(chat.id), let workspace, store.canMessageIdentity(chat.id) {
                        Task { await workspace.syncMarkUnread(peer: chat.id) }
                    }
                } label: {
                    Label(AppLanguage.text("标为未读"), systemImage: "app.badge")
                }
                .tint(.blue)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if workspace == nil {
                Button { store.togglePin(chat.id) } label: {
                    Label(pinned ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶"),
                          systemImage: pinned ? "pin.slash" : "pin")
                }
                .tint(.indigo)
            } else if let workspace, store.canMessageIdentity(chat.id) {
                Button {
                    Task { await toggleLivePin(for: chat.id, workspace: workspace) }
                } label: {
                    Label(pinned ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶"),
                          systemImage: pinned ? "pin.slash" : "pin")
                }
                .tint(.indigo)
                .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                Button {
                    Task { await toggleLiveMute(for: chat.id, workspace: workspace) }
                } label: {
                    Label(muted ? AppLanguage.text("取消免打扰") : AppLanguage.text("免打扰"),
                          systemImage: muted ? "bell" : "bell.slash")
                }
                .tint(.orange)
                .disabled(muteBusyChatID != nil || workspace.phase != .connected)
            }
        }
        .contextMenu {
            if unread > 0 {
                Button {
                    store.markRead(chat.id, queueSync: workspace != nil)
                } label: {
                    Label(AppLanguage.text("标为已读"), systemImage: "checkmark.bubble")
                }
            } else {
                Button {
                    if store.markUnread(chat.id), let workspace, store.canMessageIdentity(chat.id) {
                        Task { await workspace.syncMarkUnread(peer: chat.id) }
                    }
                } label: {
                    Label(AppLanguage.text("标为未读"), systemImage: "app.badge")
                }
            }
            if workspace == nil {
                Button {
                    store.togglePin(chat.id)
                } label: {
                    Label(pinned ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶聊天"),
                          systemImage: pinned ? "pin.slash" : "pin")
                }
            } else if let workspace, store.canMessageIdentity(chat.id) {
                Button {
                    Task { await toggleLivePin(for: chat.id, workspace: workspace) }
                } label: {
                    Label(pinned ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶聊天"),
                          systemImage: pinned ? "pin.slash" : "pin")
                }
                .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                Button {
                    Task { await toggleLiveMute(for: chat.id, workspace: workspace) }
                } label: {
                    Label(muted ? AppLanguage.text("取消免打扰") : AppLanguage.text("消息免打扰"),
                          systemImage: muted ? "bell" : "bell.slash")
                }
                .disabled(muteBusyChatID != nil || workspace.phase != .connected)
            }
            Divider()
            Button {
                reportChatTarget = chat
                showReportSheet = true
            } label: {
                Label(AppLanguage.text("投诉 / 举报"), systemImage: "exclamationmark.bubble")
            }
            Button(role: .destructive) {
                confirmDeleteChat = chat
            } label: {
                Label(AppLanguage.text("删除会话"), systemImage: "trash")
            }
            .disabled(deleteBusyChatID != nil)
        }
    }

    @MainActor
    private func performDeleteConversation(_ chat: Chat) async {
        guard deleteBusyChatID == nil else { return }
        deleteBusyChatID = chat.id
        defer { deleteBusyChatID = nil }
        do {
            if let workspace {
                if case .cacheCleanupIncomplete = try await workspace.deleteConversation(chat.id, store: store) {
                    deleteNotice = AppLanguage.text("会话已删除，但部分本机媒体缓存未能清除。")
                }
            } else {
                try store.deleteLocalConversation(chat.id)
            }
        } catch InboxError.conflictingReplay {
            deleteNotice = AppLanguage.text("当前正在同步或发送消息，暂时无法删除该会话，请稍后重试。")
        } catch {
            deleteNotice = AppLanguage.text("未能核对或保存本机会话数据，已停止删除。聊天记录和媒体缓存均已保留。")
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

    @MainActor
    private func toggleLiveMute(for chatID: String, workspace: NativeWorkspace) async {
        guard muteBusyChatID == nil,
              workspace.phase == .connected,
              workspace.inbox === store,
              store.canMessageIdentity(chatID)
        else { return }
        muteBusyChatID = chatID
        defer { muteBusyChatID = nil }
        guard let baseline = try? await workspace.loadThreadPreferences(chatID),
              baseline.supports(.mute)
        else {
            pinNotice = AppLanguage.text("当前暂不支持修改该会话的免打扰状态，请确认连接正常后重试。")
            return
        }
        let currentMuted = baseline.value(.mute) ?? store.isMuted(chatID)
        let result = await store.changeThreadPreference(
            .mute,
            to: !currentMuted,
            from: baseline,
            permitted: { workspace.phase == .connected && workspace.inbox === store },
            using: workspace
        )
        if result.status != .confirmed {
            pinNotice = result.status == .needsReview
                ? AppLanguage.text("免打扰修改结果待核对，请稍后刷新查看。")
                : AppLanguage.text("免打扰设置未能完成，请稍后重试。")
        }
    }

    private func filters(_ listing: ConversationListing) -> some View {
        let unreadChatsCount = listing.chats.filter { store.unread(in: $0.id) > 0 }.count
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(AppLanguage.text("全部"), count: listing.totalUnread, selected: categories.isEmpty && !unreadOnlyFilter) {
                    categories = []
                    unreadOnlyFilter = false
                }
                chip(AppLanguage.text("未读"), count: unreadChatsCount, selected: unreadOnlyFilter) {
                    unreadOnlyFilter.toggle()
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

    private func loadOnlineBanner() async {
        guard let workspace, workspace.phase == .connected, !Task.isCancelled else {
            onlineBannerDevices = nil
            return
        }
        if case .success(let reply) = await workspace.callMobileFeature("get_online_info", params: ["language": "zh_CN"]) {
            onlineBannerDevices = reply.onlineDevices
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

private extension ConversationBox {
    var localizedTitle: String {
        switch self {
        case .officialAccounts: AppLanguage.text("公众号")
        case .serviceNotices: AppLanguage.text("服务通知")
        }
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
struct WeComBadge: View {
    let corpName: String?
    var fallback: String.LocalizationValue = "企业微信"

    var body: some View {
        let suffix = (corpName?.isEmpty == false ? corpName! : AppLanguage.text(fallback))
        Text("@\(suffix)")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.orange)
            .lineLimit(1)
    }
}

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
        let isSelf = workspace.map { !$0.account.isEmpty && chat.id.caseInsensitiveCompare($0.account) == .orderedSame } ?? false
        let isKnownContact = room != nil && (store?.canMessageIdentity(chat.id) == true)
        let effectiveRoom: String? = (isSelf || isKnownContact) ? nil : room
        let identity = "\(workspace?.account ?? "")|\(effectiveRoom ?? "")|\(chat.id)"
        let displayImage: UIImage? = (loaded?.identity == identity ? loaded?.image : nil)
            ?? store.flatMap { workspace?.cachedAvatarInMemory(peer: chat.id, room: effectiveRoom, store: $0) }
        let shape = RoundedRectangle(cornerRadius: size * 0.29)
        let taskKey = displayImage == nil
            ? "\(identity)|\(workspace?.avatarEpoch.uuidString ?? "off")"
            : ""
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
            .task(id: taskKey) {
                guard !Task.isCancelled, !taskKey.isEmpty else { return }
                if loaded?.identity != identity { loaded = nil }
                if loaded == nil, let store, let workspace {
                    if let cached = workspace.cachedAvatarInMemory(peer: chat.id, room: effectiveRoom, store: store) {
                        loaded = (identity, cached)
                    } else if let disk = await workspace.loadDiskCachedAvatar(peer: chat.id, room: effectiveRoom, store: store) {
                        guard !Task.isCancelled else { return }
                        loaded = (identity, disk)
                    }
                }
                guard let store, let workspace,
                      let request = workspace.avatarRequest(peer: chat.id, room: effectiveRoom, store: store) else { return }
                if loaded == nil, let image = workspace.cachedAvatar(request, store: store) {
                    loaded = (identity, image)
                }
                while !Task.isCancelled,
                      workspace.avatarRequest(peer: chat.id, room: effectiveRoom, store: store) == request {
                    let result = await workspace.loadAvatar(request, store: store)
                    guard !Task.isCancelled,
                          workspace.avatarRequest(peer: chat.id, room: effectiveRoom, store: store) == request else { return }
                    if let image = result.image { loaded = (identity, image) }
                    do { try await Task.sleep(for: result.refreshAfter) }
                    catch { return }
                }
            }
    }
}

@MainActor
private struct FoldedSummaryRow: View {
    @Environment(\.timeZone) private var timeZone
    let store: DemoStore
    let chat: Chat
    let latest: ChatMessage?
    let count: Int
    let unread: Int

    private var summary: String {
        let title = store.currentTitle(chat)
        guard let latest else { return title }
        let text = store.isRecalled(latest.serviceKey) ? AppLanguage.text("消息已撤回") : store.displayBody(latest)
        let sender = chat.group && !latest.outgoing ? store.verifiedSender(latest)?.displayName : nil
        return [title, sender, String(text.prefix(160))].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "tray.2.fill").font(.title2)
                .frame(width: 46, height: 46).foregroundStyle(.tint)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Circle().fill(.secondary).frame(width: 9, height: 9)
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("折叠会话").font(.body.weight(.semibold))
                    Text(verbatim: String(count)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let latest {
                        Text(latest.date, format: ConversationTimestamp.style(in: timeZone))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: WeChatEmojiDisplay.bundled.render(summary))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 7).accessibilityElement(children: .combine)
        .accessibilityValue(Text("\(unread) 条未读"))
    }
}

@MainActor
private struct ConversationBoxSummaryRow: View {
    @Environment(\.timeZone) private var timeZone
    let box: ConversationBox
    let store: DemoStore
    let workspace: NativeWorkspace?
    let chats: [Chat]
    let latestByID: [String: ChatMessage]

    private var totalUnread: Int {
        chats.reduce(0) { $0 + store.unread(in: $1.id) }
    }

    private var unmutedUnread: Int {
        chats.reduce(0) { $0 + (store.isMuted($1.id) ? 0 : store.unread(in: $1.id)) }
    }

    private var leadChat: Chat? { chats.first }
    private var leadMessage: ChatMessage? { leadChat.flatMap { latestByID[$0.id] } }

    private var summary: String {
        let prefix: String
        if totalUnread > 0 {
            prefix = box == .serviceNotices ? "[\(totalUnread)条通知] " : "[\(totalUnread)条] "
        } else {
            prefix = ""
        }
        guard let leadChat else { return "\(chats.count) 个会话" }
        guard let leadMessage else { return prefix + store.currentTitle(leadChat) }
        let body = store.isRecalled(leadMessage.serviceKey)
            ? AppLanguage.text("消息已撤回")
            : store.displayBody(leadMessage)
        let clipped = String(body.prefix(160))
        if leadChat.id == box.holderPeerID || leadChat.id == "notification_messages" {
            return prefix + clipped
        }
        return prefix + "\(store.currentTitle(leadChat))：\(clipped)"
    }

    var body: some View {
        HStack(spacing: 12) {
            Avatar(chat: box.holderChat, size: 46, store: store, workspace: workspace)
                .overlay(alignment: .topTrailing) {
                    if box == .serviceNotices && unmutedUnread > 0 {
                        Text(unmutedUnread > 99 ? "99+" : String(unmutedUnread))
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.red, in: Capsule())
                            .offset(x: 4, y: -4)
                            .accessibilityHidden(true)
                    } else if totalUnread > 0 {
                        Circle()
                            .fill(box == .officialAccounts ? Color.red.opacity(0.85) : Color.secondary)
                            .frame(width: 9, height: 9)
                            .accessibilityHidden(true)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(box.localizedTitle).font(.body.weight(.semibold))
                    Text(verbatim: String(chats.count)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let leadMessage {
                        Text(leadMessage.date, format: ConversationTimestamp.style(in: timeZone))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: WeChatEmojiDisplay.bundled.render(summary))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text("\(totalUnread) 条未读"))
    }
}

@MainActor
private struct ConversationBoxView: View {
    let box: ConversationBox
    let store: DemoStore
    let workspace: NativeWorkspace?
    var unreadOnly: Bool = false

    @State private var searchText = ""
    @State private var pinBusyChatID: String?
    @State private var muteBusyChatID: String?
    @State private var deleteBusyChatID: String?
    @State private var confirmDeleteChat: Chat?
    @State private var reportChatTarget: Chat?
    @State private var showReportSheet = false
    @State private var actionNotice: String?

    var body: some View {
        boxListContent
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
                        Task { await performDelete(chat) }
                    }
                }
                Button(AppLanguage.text("取消"), role: .cancel) { confirmDeleteChat = nil }
            } message: {
                Text("将清除该会话的全部本机聊天记录及已保存的图片、视频、语音、文件等媒体缓存，此操作无法恢复。")
            }
            .alert(
                AppLanguage.text("提示"),
                isPresented: Binding(
                    get: { actionNotice != nil },
                    set: { if !$0 { actionNotice = nil } }
                )
            ) {
                Button(AppLanguage.text("知道了"), role: .cancel) { actionNotice = nil }
            } message: {
                Text(actionNotice ?? "")
            }
            .sheet(isPresented: $showReportSheet) {
                ReportViolationSheet(
                    workspace: workspace,
                    targetTitle: reportChatTarget.map { store.currentTitle($0) },
                    targetID: reportChatTarget?.id
                )
            }
    }

    private var boxListContent: some View {
        let listing = store.conversationListing("", categories: [])
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let allBoxRows = listing.chats.filter { chat in
            store.conversationBox(for: chat.id) == box &&
                !store.isHiddenRemovedBusinessPeer(chat.id) &&
                (!unreadOnly || store.unread(in: chat.id) > 0)
        }
        let rows = term.isEmpty ? allBoxRows : allBoxRows.filter { chat in
            if store.matchesIdentity(chat, term: term) {
                return true
            }
            if let latest = listing.latest[chat.id] {
                return store.displayBody(latest).localizedStandardContains(term)
            }
            return false
        }
        let totalUnread = allBoxRows.reduce(0) { $0 + store.unread(in: $1.id) }
        return List {
            ForEach(rows) { chat in
                boxRow(chat, latest: listing.latest[chat.id])
            }
        }
        .listStyle(.plain)
        .refreshable {
            await workspace?.refreshDirectory()
        }
        .onAppear {
            workspace?.schedulePeerStatusCheck(allBoxRows.filter { $0.id.hasPrefix("gh_") }.map(\.id))
        }
        .searchable(text: $searchText, prompt: Text("搜索\(box.title)"))
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView("暂无\(box.title)消息", systemImage: box.fallbackSymbol)
            }
        }
        .navigationTitle(box.localizedTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if totalUnread > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(AppLanguage.text("全部已读")) {
                        for row in allBoxRows where store.unread(in: row.id) > 0 {
                            store.markRead(row.id, queueSync: workspace != nil)
                        }
                    }
                }
            }
        }
    }

    private func boxRow(_ chat: Chat, latest: ChatMessage?) -> some View {
        let unread = store.unread(in: chat.id)
        let muted = store.isMuted(chat.id)
        return NavigationLink {
            Conversation(chat: chat, store: store, native: workspace)
        } label: {
            ChatRow(chat: chat, latest: latest, unread: unread,
                    pinned: false, muted: muted, store: store, workspace: workspace)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if unread > 0 {
                Button {
                    store.markRead(chat.id, queueSync: workspace != nil)
                } label: {
                    Label(AppLanguage.text("标为已读"), systemImage: "checkmark.bubble")
                }
                .tint(.teal)
            } else {
                Button {
                    if store.markUnread(chat.id), let workspace, store.canMessageIdentity(chat.id) {
                        Task { await workspace.syncMarkUnread(peer: chat.id) }
                    }
                } label: {
                    Label(AppLanguage.text("标为未读"), systemImage: "app.badge")
                }
                .tint(.blue)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if workspace == nil {
                Button {
                    store.togglePin(chat.id)
                } label: {
                    Label("置顶移出", systemImage: "pin")
                }
                .tint(.indigo)
            } else if let workspace, store.canMessageIdentity(chat.id) {
                Button {
                    Task { await pinOut(chat.id, workspace: workspace) }
                } label: {
                    Label("置顶移出", systemImage: "pin")
                }
                .tint(.indigo)
                .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                Button {
                    Task { await toggleMute(chat.id, workspace: workspace) }
                } label: {
                    Label(muted ? AppLanguage.text("取消免打扰") : AppLanguage.text("免打扰"),
                          systemImage: muted ? "bell" : "bell.slash")
                }
                .tint(.orange)
                .disabled(muteBusyChatID != nil || workspace.phase != .connected)
            }
        }
        .contextMenu {
            if unread > 0 {
                Button {
                    store.markRead(chat.id, queueSync: workspace != nil)
                } label: {
                    Label(AppLanguage.text("标为已读"), systemImage: "checkmark.bubble")
                }
            } else {
                Button {
                    if store.markUnread(chat.id), let workspace, store.canMessageIdentity(chat.id) {
                        Task { await workspace.syncMarkUnread(peer: chat.id) }
                    }
                } label: {
                    Label(AppLanguage.text("标为未读"), systemImage: "app.badge")
                }
            }
            if workspace == nil {
                Button {
                    store.togglePin(chat.id)
                } label: {
                    Label("置顶聊天（移出收纳）", systemImage: "pin")
                }
            } else if let workspace, store.canMessageIdentity(chat.id) {
                Button {
                    Task { await pinOut(chat.id, workspace: workspace) }
                } label: {
                    Label("置顶聊天（移出收纳）", systemImage: "pin")
                }
                .disabled(pinBusyChatID != nil || workspace.phase != .connected)
                Button {
                    Task { await toggleMute(chat.id, workspace: workspace) }
                } label: {
                    Label(muted ? AppLanguage.text("取消免打扰") : AppLanguage.text("消息免打扰"),
                          systemImage: muted ? "bell" : "bell.slash")
                }
                .disabled(muteBusyChatID != nil || workspace.phase != .connected)
            }
            Divider()
            Button {
                reportChatTarget = chat
                showReportSheet = true
            } label: {
                Label(AppLanguage.text("投诉 / 举报"), systemImage: "exclamationmark.bubble")
            }
            Button(role: .destructive) {
                confirmDeleteChat = chat
            } label: {
                Label(AppLanguage.text("删除会话"), systemImage: "trash")
            }
            .disabled(deleteBusyChatID != nil)
        }
    }

    @MainActor
    private func pinOut(_ chatID: String, workspace: NativeWorkspace) async {
        guard pinBusyChatID == nil,
              workspace.phase == .connected,
              workspace.inbox === store,
              store.canMessageIdentity(chatID) else { return }
        pinBusyChatID = chatID
        defer { pinBusyChatID = nil }
        guard let baseline = try? await workspace.loadThreadPreferences(chatID),
              baseline.supports(.pin) else {
            actionNotice = AppLanguage.text("当前暂不支持修改该会话的置顶状态，请确认连接正常后重试。")
            return
        }
        let result = await store.changeThreadPreference(
            .pin,
            to: true,
            from: baseline,
            permitted: { workspace.phase == .connected && workspace.inbox === store },
            using: workspace
        )
        if result.status != .confirmed {
            actionNotice = result.status == .needsReview
                ? AppLanguage.text("置顶修改结果待核对，请稍后刷新查看。")
                : AppLanguage.text("置顶设置未能完成，请稍后重试。")
        }
    }

    @MainActor
    private func toggleMute(_ chatID: String, workspace: NativeWorkspace) async {
        guard muteBusyChatID == nil,
              workspace.phase == .connected,
              workspace.inbox === store,
              store.canMessageIdentity(chatID) else { return }
        muteBusyChatID = chatID
        defer { muteBusyChatID = nil }
        guard let baseline = try? await workspace.loadThreadPreferences(chatID),
              baseline.supports(.mute) else {
            actionNotice = AppLanguage.text("当前暂不支持修改该会话的免打扰状态，请确认连接正常后重试。")
            return
        }
        let currentMuted = baseline.value(.mute) ?? store.isMuted(chatID)
        let result = await store.changeThreadPreference(
            .mute,
            to: !currentMuted,
            from: baseline,
            permitted: { workspace.phase == .connected && workspace.inbox === store },
            using: workspace
        )
        if result.status != .confirmed {
            actionNotice = result.status == .needsReview
                ? AppLanguage.text("免打扰修改结果待核对，请稍后刷新查看。")
                : AppLanguage.text("免打扰设置未能完成，请稍后重试。")
        }
    }

    @MainActor
    private func performDelete(_ chat: Chat) async {
        guard deleteBusyChatID == nil else { return }
        deleteBusyChatID = chat.id
        defer { deleteBusyChatID = nil }
        do {
            if let workspace {
                if case .cacheCleanupIncomplete = try await workspace.deleteConversation(chat.id, store: store) {
                    actionNotice = AppLanguage.text("会话已删除，但部分本机媒体缓存未能清除。")
                }
            } else {
                try store.deleteLocalConversation(chat.id)
            }
        } catch InboxError.conflictingReplay {
            actionNotice = AppLanguage.text("当前正在同步或发送消息，暂时无法删除该会话，请稍后重试。")
        } catch {
            actionNotice = AppLanguage.text("未能核对或保存本机会话数据，已停止删除。聊天记录和媒体缓存均已保留。")
        }
    }
}

@MainActor
private struct FoldedConversations: View {
    let store: DemoStore
    @State private var settings: Chat?
    let workspace: NativeWorkspace?
    let categories: Set<ConversationCategory>

    var body: some View {
        let listing = store.conversationListing("", categories: categories)
        let rows = listing.chats.filter { store.isFolded($0.id) }
        List {
            ForEach(rows) { chat in
                NavigationLink {
                    Conversation(chat: chat, store: store, native: workspace)
                } label: {
                    ChatRow(chat: chat, latest: listing.latest[chat.id], unread: store.unread(in: chat.id),
                            pinned: false, muted: true, store: store, workspace: workspace)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if workspace != nil {
                        Button { settings = chat } label: {
                            Label("会话设置", systemImage: "slider.horizontal.3")
                        }.tint(.indigo)
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay { if rows.isEmpty { ContentUnavailableView("暂无折叠会话", systemImage: "tray") } }
        .navigationTitle("折叠会话")
        .sheet(item: $settings) { chat in
            if let workspace {
                NavigationStack {
                    ThreadPreferencesPanel(chat: chat, store: store, workspace: workspace)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { settings = nil } } }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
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
            store.isGroupDeparted(chat.id) ? AppLanguage.text("已退出群聊") : nil,
            store.isContactRemoved(chat.id) ? AppLanguage.text("已删除") : nil,
            pinned ? AppLanguage.text("已置顶") : nil,
            muted ? AppLanguage.text("消息免打扰") : nil,
            unread > 0 ? AppLanguage.text("chat.unread", defaultValue: "\(unread) 条未读") : nil,
        ]
        return ListFormatter.localizedString(byJoining: labels.compactMap { $0 })
    }

    var body: some View {
        let savedDraft = store.savedComposerDraft(in: chat.id)
        let mentionKind = unread > 0 ? store.unreadMentionKind(in: chat.id) : nil
        let isWatchedAlert: Bool = {
            if chat.group {
                guard unread > 0, let latest, !latest.outgoing,
                      let senderID = latest.groupSenderID ?? store.verifiedSender(latest)?.id else { return false }
                return WatchMembersStore.shared.isWatched(senderID, in: chat.id)
            } else {
                return WatchMembersStore.shared.isWatched(chat.id, in: chat.id)
            }
        }()
        let previewText = latest.map { store.sessionPreviewText(for: $0, in: chat) } ?? AppLanguage.text("暂无消息")

        HStack(spacing: 12) {
            Avatar(chat: chat, store: store, workspace: workspace)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        if muted {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 9, height: 9)
                                .offset(x: 2, y: -2)
                                .accessibilityHidden(true)
                        } else {
                            Text(unread > 99 ? "99+" : String(unread))
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, unread > 9 ? 5 : 6)
                                .padding(.vertical, 2)
                                .background(Color.red, in: Capsule())
                                .offset(x: 4, y: -4)
                                .accessibilityHidden(true)
                        }
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(store.currentTitle(chat))
                        .font(.body.weight(unread > 0 ? .bold : .semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if chat.id.hasSuffix("@openim") || chat.id.hasSuffix("@kefu.openim") {
                        WeComBadge(
                            corpName: store.snapshot.directory?.contacts[chat.id]?.corpName,
                            fallback: chat.id.hasSuffix("@kefu.openim") ? "微信客服" : "企业微信"
                        )
                    }
                    if store.isGroupDeparted(chat.id) {
                        Text(AppLanguage.text("已退出群聊"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    } else if store.isContactRemoved(chat.id) {
                        Text(AppLanguage.text("已删除"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    if isWatchedAlert {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityLabel(AppLanguage.text("特别关注"))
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
                HStack(spacing: 4) {
                    if let savedDraft {
                        Text(AppLanguage.text("[草稿]"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red)
                        Text(verbatim: WeChatEmojiDisplay.bundled.render(savedDraft.input.text.trimmingCharacters(in: .whitespacesAndNewlines)))
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                            .lineLimit(1)
                    } else {
                        if let mentionKind {
                            Text(mentionKind == .atMe ? AppLanguage.text("[有人@我]") : AppLanguage.text("[@所有人]"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.red)
                        } else if isWatchedAlert && unread > 0 {
                            Text(AppLanguage.text("[关注的人]"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                        } else if muted && unread > 0 {
                            Text(AppLanguage.text("[\(unread)条]"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: WeChatEmojiDisplay.bundled.render(previewText))
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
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

// MARK: - 隐私、授权与帮助入口分区

@MainActor
private struct SettingsPrivacyAndSupportSection: View {
    let native: NativeWorkspace?
    let store: DemoStore
    @State private var showAuthorizationManager = false
    @State private var showPersonalInfoInventory = false
    @State private var showHelpFeedback = false
    @State private var showReportViolation = false

    var body: some View {
        Section(AppLanguage.text("隐私授权与帮助")) {
            Button {
                showAuthorizationManager = true
            } label: {
                Label(AppLanguage.text("授权管理中心"), systemImage: "checkmark.shield")
            }
            Button {
                showPersonalInfoInventory = true
            } label: {
                Label(AppLanguage.text("个人信息收集清单"), systemImage: "list.bullet.rectangle")
            }
            Button {
                showHelpFeedback = true
            } label: {
                Label(AppLanguage.text("帮助与反馈"), systemImage: "questionmark.circle")
            }
            Button {
                showReportViolation = true
            } label: {
                Label(AppLanguage.text("投诉与举报"), systemImage: "exclamationmark.bubble")
            }
        }
        .sheet(isPresented: $showAuthorizationManager) {
            AuthorizationManagerSheet(workspace: native, store: store)
        }
        .sheet(isPresented: $showPersonalInfoInventory) {
            PersonalInfoInventorySheet(workspace: native, store: store)
        }
        .sheet(isPresented: $showHelpFeedback) {
            HelpFeedbackAndReportSheet(workspace: native)
        }
        .sheet(isPresented: $showReportViolation) {
            ReportViolationSheet(workspace: native)
        }
    }
}

// MARK: - 深度清理 · 按聊天管理媒体

@MainActor
struct DeepStorageCleanerSheet: View {
    let native: NativeWorkspace
    let liveInbox: DemoStore?

    @Environment(\.dismiss) private var dismiss
    @State private var summaries: [SQLiteInbox.ThreadMediaUsageSummary] = []
    @State private var selectedThreads: Set<String> = []
    @State private var cleanImages = true
    @State private var cleanVideos = true
    @State private var cleanFiles = true
    @State private var cleanOther = false
    @State private var loading = true
    @State private var cleaning = false
    @State private var feedback: String?
    @State private var confirmClean = false

    private var selectedBytes: UInt64 {
        summaries.filter { selectedThreads.contains($0.threadID) }.reduce(0) { total, item in
            var add: UInt64 = 0
            if cleanImages { add += item.imageBytes }
            if cleanVideos { add += item.videoBytes }
            if cleanFiles { add += item.fileBytes }
            if cleanOther { add += item.otherBytes }
            return total + add
        }
    }

    private var totalCachedBytes: UInt64 {
        summaries.reduce(0) { $0 + $1.totalBytes }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if loading {
                    Spacer()
                    ProgressView(AppLanguage.text("正在扫描各会话媒体缓存…"))
                    Spacer()
                } else if summaries.isEmpty {
                    Spacer()
                    ContentUnavailableView(
                        AppLanguage.text("暂无可清理的本地媒体缓存"),
                        systemImage: "sparkles",
                        description: Text(AppLanguage.text("当前账号下的图片、视频与文件缓存已处于干净状态。"))
                    )
                    Spacer()
                } else {
                    List {
                        Section {
                            Toggle(AppLanguage.text("清理图片 / 原图缓存"), isOn: $cleanImages)
                            Toggle(AppLanguage.text("清理视频 / 原视频缓存"), isOn: $cleanVideos)
                            Toggle(AppLanguage.text("清理接收的本地文件"), isOn: $cleanFiles)
                            Toggle(AppLanguage.text("清理语音 / 表情等其他缓存"), isOn: $cleanOther)
                        } header: {
                            Text(AppLanguage.text("选择要清理的媒体类型"))
                        } footer: {
                            Text("\(AppLanguage.text("当前总计"))：\(formatBytes(totalCachedBytes))")
                        }

                        Section {
                            ForEach(summaries) { item in
                                let isSelected = selectedThreads.contains(item.threadID)
                                Button {
                                    if isSelected { selectedThreads.remove(item.threadID) }
                                    else { selectedThreads.insert(item.threadID) }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(isSelected ? AppPalette.accent : .secondary)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(displayTitle(for: item.threadID))
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(detailLine(for: item))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                        Spacer()
                                        Text(formatBytes(item.totalBytes))
                                            .font(.subheadline.monospacedDigit().weight(.medium))
                                            .foregroundStyle(.primary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            HStack {
                                Text(AppLanguage.text("按占用体积倒序"))
                                Spacer()
                                Button(selectedThreads.count == summaries.count ? AppLanguage.text("取消全选") : AppLanguage.text("全选")) {
                                    if selectedThreads.count == summaries.count {
                                        selectedThreads.removeAll()
                                    } else {
                                        selectedThreads = Set(summaries.map(\.threadID))
                                    }
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }

                        if let feedback {
                            Section {
                                Text(feedback)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                VStack(spacing: 8) {
                    if !summaries.isEmpty {
                        Button(role: .destructive) {
                            confirmClean = true
                        } label: {
                            HStack {
                                if cleaning { ProgressView().padding(.trailing, 4) }
                                Text(selectedBytes > 0
                                     ? AppLanguage.text("清理已选缓存 (\(formatBytes(selectedBytes)))")
                                     : AppLanguage.text("请选择会话与类型"))
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(cleaning || selectedBytes == 0)
                    }
                    Text(AppLanguage.text("仅清理本地缓存文件，文字聊天记录完整保留"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .background(.ultraThinMaterial)
            }
            .navigationTitle(AppLanguage.text("深度清理 · 按聊天管理媒体"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await scan() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading || cleaning)
                }
            }
            .task { await scan() }
            .alert(AppLanguage.text("确认清理已选本地缓存？"), isPresented: $confirmClean) {
                Button(AppLanguage.text("确认清理"), role: .destructive) {
                    Task { await performClean() }
                }
                Button(AppLanguage.text("取消"), role: .cancel) {}
            } message: {
                Text(AppLanguage.text("将删除已勾选会话中的 \(formatBytes(selectedBytes)) 本地媒体缓存，文字聊天记录完整保留。"))
            }
        }
    }

    private func displayTitle(for threadID: String) -> String {
        if threadID == "__other__" {
            return AppLanguage.text("未关联会话缓存 / 其他临时媒体")
        }
        if let chat = liveInbox?.chats.first(where: { $0.id == threadID }) {
            return liveInbox?.currentTitle(chat) ?? chat.title
        }
        return threadID
    }

    private func detailLine(for item: SQLiteInbox.ThreadMediaUsageSummary) -> String {
        var parts: [String] = []
        if item.imageBytes > 0 { parts.append("原图 \(formatBytes(item.imageBytes))") }
        if item.videoBytes > 0 { parts.append("视频 \(formatBytes(item.videoBytes))") }
        if item.fileBytes > 0 { parts.append("文件 \(formatBytes(item.fileBytes))") }
        if item.otherBytes > 0 { parts.append("其他 \(formatBytes(item.otherBytes))") }
        return parts.joined(separator: " · ")
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func cacheDirectories() async -> [URL] {
        let account = native.account
        let reg = await AccountMediaCache.shared.storageDirectory(account: account)
        let per = await AccountMediaCache.shared.persistentStorageDirectory(account: account)
        return [reg, per].compactMap { $0 }
    }

    private func scan() async {
        loading = true
        defer { loading = false }
        let account = native.account
        let dirs = await cacheDirectories()
        let scanned = await Task.detached(priority: .utility) {
            SQLiteInbox.scanThreadMediaUsage(account: account, mediaDirectories: dirs)
        }.value
        summaries = scanned
        if selectedThreads.isEmpty {
            selectedThreads = Set(scanned.prefix(3).map(\.threadID))
        } else {
            let valid = Set(scanned.map(\.threadID))
            selectedThreads = selectedThreads.intersection(valid)
        }
    }

    private func performClean() async {
        guard !cleaning else { return }
        cleaning = true
        defer { cleaning = false }
        let dirs = await cacheDirectories()
        var urlsToRemove: [URL] = []
        for item in summaries where selectedThreads.contains(item.threadID) {
            if cleanImages { urlsToRemove.append(contentsOf: item.imagePaths) }
            if cleanVideos { urlsToRemove.append(contentsOf: item.videoPaths) }
            if cleanFiles { urlsToRemove.append(contentsOf: item.filePaths) }
            if cleanOther { urlsToRemove.append(contentsOf: item.otherPaths) }
        }
        let targetBytes = selectedBytes
        let removedCount = await Task.detached(priority: .utility) { () -> Int in
            let fm = FileManager.default
            let allowedRoots = dirs.map { $0.standardizedFileURL.path }
            var count = 0
            for url in urlsToRemove {
                let path = url.standardizedFileURL.path
                guard allowedRoots.contains(where: { path.hasPrefix($0 + "/") }) else { continue }
                if (try? fm.removeItem(at: url)) != nil {
                    count += 1
                }
            }
            return count
        }.value
        liveInbox?.invalidateSentMediaPreviews()
        feedback = AppLanguage.text("已清理 \(removedCount) 项本地媒体缓存（约 \(formatBytes(targetBytes))），文字聊天记录完整保留。")
        await scan()
    }
}

// MARK: - 设置内搜索

@MainActor
struct SettingsSearchSheet: View {
    let store: DemoStore
    let native: NativeWorkspace?
    let liveInbox: DemoStore?
    @Binding var appearance: AppAppearance
    @Binding var language: AppLanguage

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var activeModal: ModalTarget?

    private enum ModalTarget: String, Identifiable {
        case deepCleaner, careQuickCall, hearingAid, authorization, inventory, helpFeedback, reportViolation
        var id: String { rawValue }
    }

    private enum EntryTarget {
        case onlineDevices
        case massSend
        case hiddenConversations
        case quickReply
        case scheduleReminders
        case deepCleaner
        case appearance
        case careQuickCall
        case hearingAid
        case callKitToggle
        case focusModeToggle
        case appLock
        case discoverSettings
        case invoiceTitles
        case authorization
        case personalInventory
        case helpFeedback
        case reportViolation
        case localStorage
        case mediaDownload
        case translateLanguage
        case chatMigration
        case notificationSettings
        case msgRemind
        case ringBack
        case inactiveContacts
        case mobileContacts
    }

    private struct SearchEntry: Identifiable {
        let id: String
        let title: String
        let category: String
        let keywords: [String]
        let symbol: String
        let requiresNative: Bool
        let target: EntryTarget

        func matches(_ q: String) -> Bool {
            if q.isEmpty { return true }
            return title.localizedStandardContains(q)
                || category.localizedStandardContains(q)
                || keywords.contains(where: { $0.localizedStandardContains(q) })
        }
    }

    private var entries: [SearchEntry] {
        [
            .init(id: "online", title: "多端在线设备", category: "账号与连接", keywords: ["设备", "Mac", "Windows", "iPad", "desktop"], symbol: "laptopcomputer.and.iphone", requiresNative: true, target: .onlineDevices),
            .init(id: "mass", title: "群发助手", category: "效率工具", keywords: ["群发", "批量", "通知", "mass"], symbol: "megaphone", requiresNative: true, target: .massSend),
            .init(id: "hidden", title: "隐藏会话管理", category: "隐私安全", keywords: ["隐藏", "密聊", "会话", "hidden"], symbol: "eye.slash", requiresNative: true, target: .hiddenConversations),
            .init(id: "quickreply", title: "快捷回复管理", category: "效率工具", keywords: ["常用语", "回复", "模板", "reply"], symbol: "text.bubble", requiresNative: false, target: .quickReply),
            .init(id: "schedule", title: "日程管理与强提醒", category: "提醒与通知", keywords: ["强提醒", "日程", "闹钟", "schedule", "force"], symbol: "calendar.badge.clock", requiresNative: true, target: .scheduleReminders),
            .init(id: "cleaner", title: "存储深度清理", category: "存储与媒体", keywords: ["深度清理", "缓存", "空间", "原图", "视频", "storage"], symbol: "sparkles", requiresNative: true, target: .deepCleaner),
            .init(id: "care", title: "关怀模式与外观", category: "关怀与字体", keywords: ["关怀", "大字", "朗读", "外观", "深色", "字体"], symbol: "textformat.size.larger", requiresNative: false, target: .appearance),
            .init(id: "carecall", title: "关怀一键通话", category: "关怀与字体", keywords: ["家人", "通话", "一键", "长辈", "call"], symbol: "phone.circle.fill", requiresNative: false, target: .careQuickCall),
            .init(id: "hearing", title: "无障碍 · 听障助听模式", category: "关怀与字体", keywords: ["助听", "字幕", "听障", "语音转文字", "播报"], symbol: "ear.and.waveform", requiresNative: false, target: .hearingAid),
            .init(id: "callkit", title: "通话原生系统界面 (CallKit)", category: "提醒与通知", keywords: ["CallKit", "来电", "系统通话", "原生"], symbol: "phone.badge.waveform", requiresNative: false, target: .callKitToggle),
            .init(id: "focus", title: "跟随系统专注模式自动静音", category: "提醒与通知", keywords: ["专注", "勿扰", "静音", "focus"], symbol: "moon.circle", requiresNative: false, target: .focusModeToggle),
            .init(id: "applock", title: "Face ID / 密码应用锁", category: "隐私安全", keywords: ["应用锁", "密码", "面容", "lock", "Face ID"], symbol: "lock.shield", requiresNative: false, target: .appLock),
            .init(id: "discover", title: "发现页开关与朋友权限", category: "隐私安全", keywords: ["发现页", "朋友圈", "视频号", "看一看", "开关", "隐私"], symbol: "hand.raised", requiresNative: false, target: .discoverSettings),
            .init(id: "invoice", title: "发票抬头", category: "服务与账号", keywords: ["发票", "税号", "抬头", "invoice"], symbol: "doc.text", requiresNative: true, target: .invoiceTitles),
            .init(id: "auth", title: "授权管理中心", category: "隐私授权", keywords: ["授权", "小程序权限", "服务号", "系统权限"], symbol: "checkmark.shield", requiresNative: false, target: .authorization),
            .init(id: "inventory", title: "个人信息收集清单", category: "隐私授权", keywords: ["清单", "收集", "导出", "JSON", "个人资料"], symbol: "list.bullet.rectangle", requiresNative: false, target: .personalInventory),
            .init(id: "help", title: "帮助与反馈", category: "支持与安全", keywords: ["帮助", "反馈", "自检", "日志", "FAQ"], symbol: "questionmark.circle", requiresNative: false, target: .helpFeedback),
            .init(id: "report", title: "投诉与举报", category: "支持与安全", keywords: ["投诉", "举报", "违规", "weixin110"], symbol: "exclamationmark.bubble", requiresNative: false, target: .reportViolation),
            .init(id: "localstorage", title: "本机存储", category: "存储与媒体", keywords: ["存储", "数据库", "清理"], symbol: "internaldrive", requiresNative: true, target: .localStorage),
            .init(id: "mediadl", title: "自动下载媒体", category: "存储与媒体", keywords: ["自动下载", "媒体", "图片", "视频"], symbol: "arrow.down.circle", requiresNative: true, target: .mediaDownload),
            .init(id: "translate", title: "翻译语言", category: "偏好设置", keywords: ["翻译", "语言", "中英文"], symbol: "character.bubble", requiresNative: false, target: .translateLanguage),
            .init(id: "migration", title: "聊天记录迁移", category: "偏好设置", keywords: ["迁移", "备份", "恢复"], symbol: "externaldrive.badge.timemachine", requiresNative: false, target: .chatMigration),
            .init(id: "sysnotice", title: "系统通知权限", category: "提醒与通知", keywords: ["通知", "角标", "横幅", "测试通知"], symbol: "bell.badge", requiresNative: false, target: .notificationSettings),
            .init(id: "msgremind", title: "消息稍后提醒", category: "提醒与通知", keywords: ["稍后提醒", "待办"], symbol: "alarm", requiresNative: false, target: .msgRemind),
            .init(id: "ringback", title: "来电铃声", category: "提醒与通知", keywords: ["铃声", "彩铃", "music"], symbol: "music.note", requiresNative: false, target: .ringBack),
            .init(id: "inactive", title: "不常联系朋友清理", category: "通讯录工具", keywords: ["清理", "僵尸粉", "不常联系"], symbol: "person.crop.circle.badge.minus", requiresNative: true, target: .inactiveContacts),
            .init(id: "mobilematch", title: "手机通讯录匹配", category: "通讯录工具", keywords: ["通讯录", "手机号", "匹配好友"], symbol: "person.2.crop.square.stack", requiresNative: true, target: .mobileContacts),
        ]
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = entries.filter { entry in
            (!entry.requiresNative || native != nil) && entry.matches(q)
        }
        NavigationStack {
            List {
                if filtered.isEmpty {
                    ContentUnavailableView(
                        AppLanguage.text("未找到匹配的设置项"),
                        systemImage: "magnifyingglass",
                        description: Text(AppLanguage.text("试试搜索“清理”、“关怀”、“助听”、“授权”或“强提醒”。"))
                    )
                } else {
                    ForEach(filtered) { entry in
                        row(for: entry)
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: AppLanguage.text("搜索设置、功能或开关"))
            .navigationTitle(AppLanguage.text("搜索设置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .sheet(item: $activeModal) { modal in
                switch modal {
                case .deepCleaner:
                    if let native {
                        DeepStorageCleanerSheet(native: native, liveInbox: liveInbox)
                    }
                case .careQuickCall:
                    CareQuickCallSheet(workspace: native, store: store)
                case .hearingAid:
                    HearingAidAssistantSheet()
                case .authorization:
                    AuthorizationManagerSheet(workspace: native, store: store)
                case .inventory:
                    PersonalInfoInventorySheet(workspace: native, store: store)
                case .helpFeedback:
                    HelpFeedbackAndReportSheet(workspace: native)
                case .reportViolation:
                    ReportViolationSheet(workspace: native)
                }
            }
        }
    }

    @ViewBuilder
    private func row(for entry: SearchEntry) -> some View {
        switch entry.target {
        case .callKitToggle:
            Toggle(isOn: Binding(
                get: { LocalCallKitCoordinator.shared.enabled },
                set: { LocalCallKitCoordinator.shared.enabled = $0 }
            )) {
                rowLabel(entry)
            }
        case .focusModeToggle:
            Toggle(isOn: Binding(
                get: { FocusModeSyncManager.shared.followFocusModeEnabled },
                set: { enabled in
                    FocusModeSyncManager.shared.followFocusModeEnabled = enabled
                    if enabled { FocusModeSyncManager.shared.requestAuthorization() }
                }
            )) {
                rowLabel(entry)
            }
        case .appLock:
            Toggle(isOn: Binding(
                get: { AppLockManager.shared.lockEnabled },
                set: { AppLockManager.shared.setEnabled($0) }
            )) {
                rowLabel(entry)
            }
        case .deepCleaner:
            Button { activeModal = .deepCleaner } label: { rowLabel(entry) }
        case .careQuickCall:
            Button { activeModal = .careQuickCall } label: { rowLabel(entry) }
        case .hearingAid:
            Button { activeModal = .hearingAid } label: { rowLabel(entry) }
        case .authorization:
            Button { activeModal = .authorization } label: { rowLabel(entry) }
        case .personalInventory:
            Button { activeModal = .inventory } label: { rowLabel(entry) }
        case .helpFeedback:
            Button { activeModal = .helpFeedback } label: { rowLabel(entry) }
        case .reportViolation:
            Button { activeModal = .reportViolation } label: { rowLabel(entry) }
        default:
            NavigationLink {
                destinationView(for: entry.target)
            } label: {
                rowLabel(entry)
            }
        }
    }

    private func rowLabel(_ entry: SearchEntry) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(AppLanguage.text(String.LocalizationValue(entry.title)))
                    .foregroundStyle(.primary)
                Text(AppLanguage.text(String.LocalizationValue(entry.category)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: entry.symbol)
                .foregroundStyle(AppPalette.accent)
        }
    }

    @ViewBuilder
    private func destinationView(for target: EntryTarget) -> some View {
        switch target {
        case .onlineDevices:
            OnlineDevicesPanel(workspace: native, store: store)
        case .massSend:
            if let native { MassSendAssistantView(workspace: native, store: store) }
        case .hiddenConversations:
            if let native { HiddenConversationsManagerSheet(workspace: native, store: store) }
        case .quickReply:
            QuickReplyManagerSheet()
        case .scheduleReminders:
            if let native { ScheduleRemindersCenterSheet(workspace: native) }
        case .appearance:
            AppAppearancePanel(selection: $appearance, workspace: native, store: store)
        case .discoverSettings:
            PrivacyAndDisplaySettingsPanel(store: store, workspace: native)
        case .invoiceTitles:
            if let native { MyInvoiceTitlesPanel(workspace: native) }
        case .localStorage:
            if let native, let inbox = liveInbox { LocalStorageSettings(store: inbox, workspace: native) }
            else { ContentUnavailableView(AppLanguage.text("连接后可用"), systemImage: "internaldrive") }
        case .mediaDownload:
            if let native { MediaDownloadSettings(workspace: native) }
        case .translateLanguage:
            SettingTranslateLanguageView()
        case .chatMigration:
            ChatMigrationPanel(store: store, workspace: native)
        case .notificationSettings:
            MessageNotificationSettingsPanel()
        case .msgRemind:
            MsgRemindCenterPanel(workspace: native)
        case .ringBack:
            RingBackHubPanel(workspace: native, store: liveInbox)
        case .inactiveContacts:
            if let native { InactiveContactsCleanupSheet(workspace: native, store: store) }
        case .mobileContacts:
            if let native { MobileContactsMatchSheet(workspace: native, store: store) }
        default:
            EmptyView()
        }
    }
}

// MARK: - 微信授权管理中心

@MainActor
struct AuthorizationManagerSheet: View {
    let workspace: NativeWorkspace?
    let store: DemoStore?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var miniProgramGrants: [MiniProgramGrantRecord] = []
    @State private var systemPermissions: [SystemPermissionItem] = []
    @State private var loading = true

    struct MiniProgramGrantRecord: Identifiable {
        let appId: String
        let title: String
        let rootDirectory: URL
        var scopes: [ScopeGrant]

        var id: String { appId }

        struct ScopeGrant: Identifiable {
            let key: String
            let title: String
            var allowed: Bool
            var id: String { key }
        }
    }

    struct SystemPermissionItem: Identifiable {
        let id: String
        let title: String
        let statusText: String
        let granted: Bool
        let symbol: String
    }

    private static let scopeTitles: [String: String] = [
        "scope.userInfo": "用户信息",
        "scope.camera": "摄像头",
        "scope.record": "麦克风",
        "scope.userLocationBackground": "短时后台定位",
        "scope.userLocation": "精确地理位置",
        "scope.userFuzzyLocation": "模糊地理位置",
        "scope.writePhotosAlbum": "保存到相册",
        "scope.bluetooth": "蓝牙设备",
        "scope.werun": "微信运动步数",
        "scope.address": "收货地址",
        "scope.invoiceTitle": "发票抬头",
        "scope.deviceMotion": "运动传感器"
    ]

    private var followedOfficialAccounts: [Chat] {
        guard let store else { return [] }
        return store.chats.filter { $0.id.hasPrefix("gh_") && !store.isContactRemoved($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if loading {
                        ProgressView(AppLanguage.text("正在读取小程序授权…"))
                    } else if miniProgramGrants.isEmpty {
                        Text(AppLanguage.text("当前账号暂无已记录的小程序授权项"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(miniProgramGrants) { app in
                            DisclosureGroup {
                                ForEach(app.scopes) { scope in
                                    HStack {
                                        Text(scope.title)
                                        Spacer()
                                        if scope.allowed {
                                            Button(AppLanguage.text("撤销"), role: .destructive) {
                                                revokeScope(appID: app.appId, scopeKey: scope.key, rootDirectory: app.rootDirectory)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        } else {
                                            Text(AppLanguage.text("已拒绝"))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                if app.scopes.contains(where: \.allowed) {
                                    Button(AppLanguage.text("一键撤销此小程序全部权限"), role: .destructive) {
                                        revokeAllScopes(app: app)
                                    }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: app.title)
                                        .font(.headline)
                                    let activeCount = app.scopes.filter(\.allowed).count
                                    Text(AppLanguage.text("已授权 \(activeCount) 项权限 · \(app.appId)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(AppLanguage.text("小程序授权"))
                } footer: {
                    Text(AppLanguage.text("撤销后，小程序下次调用对应能力时将重新请求您的确认。"))
                }

                Section(AppLanguage.text("已关注服务号与公众号 (\(followedOfficialAccounts.count))")) {
                    if followedOfficialAccounts.isEmpty {
                        Text(AppLanguage.text("暂无已关注的服务号或公众号"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(followedOfficialAccounts.prefix(30)) { chat in
                            let isService = store?.snapshot.directory?.contacts[chat.id]?.businessKind == .service
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: store?.currentTitle(chat) ?? chat.title)
                                        .font(.body)
                                    Text(verbatim: chat.id)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(isService ? AppLanguage.text("服务号") : AppLanguage.text("公众号"))
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }

                Section {
                    ForEach(systemPermissions) { perm in
                        HStack {
                            Label(perm.title, systemImage: perm.symbol)
                            Spacer()
                            Text(perm.statusText)
                                .font(.subheadline)
                                .foregroundStyle(perm.granted ? Color.green : Color.secondary)
                        }
                    }
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label(AppLanguage.text("前往 iPhone 系统设置管理权限"), systemImage: "gear")
                    }
                } header: {
                    Text(AppLanguage.text("iOS 系统权限状态"))
                }
            }
            .navigationTitle(AppLanguage.text("授权管理中心"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .task { await reloadAll() }
        }
    }

    private func reloadAll() async {
        loading = true
        defer { loading = false }

        let account = workspace?.account
        let cachedUsage = workspace?.cachedMiniProgramUsageList()
        var titleByAppID: [String: String] = [:]
        for item in MiniProgramBuiltInCatalog.allApps {
            titleByAppID[item.appId] = item.title
        }
        if let cachedUsage {
            for item in cachedUsage.starred + cachedUsage.recent where !item.appId.isEmpty {
                titleByAppID[item.appId] = item.displayName
            }
        }

        let grants = Self.scanMiniProgramGrants(account: account, titleByAppID: titleByAppID)
        miniProgramGrants = grants

        let notif = try? await MessageNotificationAccess.read()
        let cam = AVCaptureDevice.authorizationStatus(for: .video)
        let mic = AVAudioApplication.shared.recordPermission
        let speech = SFSpeechRecognizer.authorizationStatus()
        let contacts = CNContactStore.authorizationStatus(for: .contacts)
        let photoAdd = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        let focus = INFocusStatusCenter.default.authorizationStatus
        let healthAvailable = HKHealthStore.isHealthDataAvailable()

        systemPermissions = [
            .init(id: "notif", title: "通知", statusText: (notif?.canTest == true) ? "已允许" : "未允许", granted: notif?.canTest == true, symbol: "bell.badge"),
            .init(id: "cam", title: "相机", statusText: cam == .authorized ? "已允许" : (cam == .notDetermined ? "未询问" : "未允许"), granted: cam == .authorized, symbol: "camera"),
            .init(id: "mic", title: "麦克风", statusText: mic == .granted ? "已允许" : (mic == .undetermined ? "未询问" : "未允许"), granted: mic == .granted, symbol: "mic"),
            .init(id: "speech", title: "语音识别", statusText: speech == .authorized ? "已允许" : (speech == .notDetermined ? "未询问" : "未允许"), granted: speech == .authorized, symbol: "waveform"),
            .init(id: "contacts", title: "通讯录", statusText: contacts == .authorized ? "已允许" : (contacts == .notDetermined ? "未询问" : "未允许"), granted: contacts == .authorized, symbol: "person.crop.circle"),
            .init(id: "photos", title: "添加到照片", statusText: (photoAdd == .authorized || photoAdd == .limited) ? "已允许" : (photoAdd == .notDetermined ? "未询问" : "未允许"), granted: photoAdd == .authorized || photoAdd == .limited, symbol: "photo.on.rectangle"),
            .init(id: "focus", title: "专注模式状态", statusText: focus == .authorized ? "已允许" : "未允许", granted: focus == .authorized, symbol: "moon.circle"),
            .init(id: "health", title: "健康 / 微信运动", statusText: healthAvailable ? "设备支持" : "不支持", granted: healthAvailable, symbol: "heart.text.square"),
        ]
    }

    static func scanMiniProgramGrants(account: String?, titleByAppID: [String: String]) -> [MiniProgramGrantRecord] {
        let root = MiniProgramKVStore.accountRootDirectory(accountUsername: account)
        let fm = FileManager.default
        guard let subdirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var results: [MiniProgramGrantRecord] = []
        for dir in subdirs {
            let decisionsURL = dir.appendingPathComponent("host_decisions.json")
            guard fm.fileExists(atPath: decisionsURL.path) else { continue }
            let kv = MiniProgramKVStore(rootDirectory: dir, fileName: "host_decisions.json")
            let keys = kv.info().keys.filter { $0.hasPrefix("scope.") }.sorted()
            guard !keys.isEmpty else { continue }
            let scopes = keys.map { key in
                let allowed = kv.get(key: key)?.data == "1"
                return MiniProgramGrantRecord.ScopeGrant(
                    key: key,
                    title: scopeTitles[key] ?? key,
                    allowed: allowed
                )
            }
            let appId = dir.lastPathComponent
            results.append(MiniProgramGrantRecord(
                appId: appId,
                title: titleByAppID[appId] ?? appId,
                rootDirectory: dir,
                scopes: scopes
            ))
        }
        return results.sorted { $0.title < $1.title }
    }

    private func revokeScope(appID: String, scopeKey: String, rootDirectory: URL) {
        let kv = MiniProgramKVStore(rootDirectory: rootDirectory, fileName: "host_decisions.json")
        _ = kv.set(key: scopeKey, data: "0", dataType: "Boolean")
        kv.flushSync()
        if let idx = miniProgramGrants.firstIndex(where: { $0.appId == appID }),
           let sIdx = miniProgramGrants[idx].scopes.firstIndex(where: { $0.key == scopeKey }) {
            miniProgramGrants[idx].scopes[sIdx].allowed = false
        }
    }

    private func revokeAllScopes(app: MiniProgramGrantRecord) {
        let kv = MiniProgramKVStore(rootDirectory: app.rootDirectory, fileName: "host_decisions.json")
        for scope in app.scopes {
            _ = kv.set(key: scope.key, data: "0", dataType: "Boolean")
        }
        kv.flushSync()
        if let idx = miniProgramGrants.firstIndex(where: { $0.appId == app.appId }) {
            for sIdx in miniProgramGrants[idx].scopes.indices {
                miniProgramGrants[idx].scopes[sIdx].allowed = false
            }
        }
    }
}

// MARK: - 个人信息收集清单

@MainActor
struct PersonalInfoInventorySheet: View {
    let workspace: NativeWorkspace?
    let store: DemoStore?

    @Environment(\.dismiss) private var dismiss
    @State private var profile: OwnProfilePayload?
    @State private var storageUsage: NativeWorkspace.LocalStorageUsage?
    @State private var miniProgramGrants: [AuthorizationManagerSheet.MiniProgramGrantRecord] = []
    @State private var loading = true
    @State private var copiedNotice = false

    private struct InventoryExport: Codable {
        let exportedAt: String
        let accountProfile: [String: String]
        let localStorage: [String: String]
        let deviceAndNetwork: [String: String]
        let authorizations: [String: [String]]
    }

    private var exportJSONString: String {
        let formatter = ISO8601DateFormatter()
        let region = [profile?.country, profile?.province, profile?.city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var profileDict: [String: String] = [
            "account": workspace?.account ?? "offline",
            "nickname": profile?.nickname ?? workspace?.accountDisplayName ?? "",
            "alias": profile?.alias ?? "",
            "region": region,
            "signature": profile?.signature ?? "",
            "patSuffix": profile?.patSuffix ?? ""
        ]
        if let mobile = profile?.bindMobile, !mobile.isEmpty {
            profileDict["bindMobileMasked"] = masked(mobile)
        }
        var storageDict: [String: String] = [
            "chatsCount": "\(store?.chats.count ?? 0)",
            "messagesCount": "\(store?.syncedMessageCount ?? 0)"
        ]
        if let usage = storageUsage {
            storageDict["inboxBytes"] = "\(usage.inbox?.logicalBytes ?? 0)"
            storageDict["mediaCacheBytes"] = "\(usage.media?.logicalBytes ?? 0)"
            storageDict["stickersBytes"] = "\(usage.stickers?.logicalBytes ?? 0)"
            storageDict["avatarsBytes"] = "\(usage.avatars?.logicalBytes ?? 0)"
            storageDict["miniProgramsBytes"] = "\(usage.miniPrograms?.logicalBytes ?? 0)"
            storageDict["webCacheBytes"] = "\(usage.webCache?.logicalBytes ?? 0)"
        }
        let deviceDict: [String: String] = [
            "deviceModel": UIDevice.current.model,
            "systemVersion": "iOS \(UIDevice.current.systemVersion)",
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0",
            "connectionPhase": workspace?.connectionTitle ?? "未配置",
            "networkAvailable": workspace?.directNetworkAvailable == false ? "离线" : "可用"
        ]
        var authDict: [String: [String]] = [:]
        for app in miniProgramGrants {
            let active = app.scopes.filter(\.allowed).map(\.title)
            if !active.isEmpty {
                authDict[app.title] = active
            }
        }
        let payload = InventoryExport(
            exportedAt: formatter.string(from: Date()),
            accountProfile: profileDict,
            localStorage: storageDict,
            deviceAndNetwork: deviceDict,
            authorizations: authDict
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            return String(decoding: data, as: UTF8.self)
        }
        return "{}"
    }

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    ProgressView(AppLanguage.text("正在汇总本机个人信息清单…"))
                } else {
                    Section(AppLanguage.text("一、个人资料字段")) {
                        LabeledContent(AppLanguage.text("昵称"), value: profile?.nickname ?? workspace?.accountDisplayName ?? "-")
                        LabeledContent(AppLanguage.text("微信号"), value: (profile?.alias.isEmpty == false ? profile?.alias : nil) ?? workspace?.account ?? "-")
                        LabeledContent(AppLanguage.text("绑定手机"), value: (profile?.bindMobile.isEmpty == false) ? masked(profile?.bindMobile ?? "") : "未填写")
                        LabeledContent(AppLanguage.text("个性签名"), value: (profile?.signature.isEmpty == false) ? (profile?.signature ?? "") : "未填写")
                        LabeledContent(AppLanguage.text("拍一拍后缀"), value: (profile?.patSuffix.isEmpty == false) ? (profile?.patSuffix ?? "") : "未设置")
                    }

                    Section(AppLanguage.text("二、本地数据库与缓存体积")) {
                        LabeledContent(AppLanguage.text("本机会话总数"), value: "\(store?.chats.count ?? 0)")
                        LabeledContent(AppLanguage.text("已同步消息数"), value: "\(store?.syncedMessageCount ?? 0)")
                        LabeledContent(AppLanguage.text("收件箱数据库"), value: formatFootprint(storageUsage?.inbox))
                        LabeledContent(AppLanguage.text("媒体文件缓存"), value: formatFootprint(storageUsage?.media))
                        LabeledContent(AppLanguage.text("头像与表情缓存"), value: formatBytes((storageUsage?.avatars?.logicalBytes ?? 0) + (storageUsage?.stickers?.logicalBytes ?? 0)))
                        LabeledContent(AppLanguage.text("小程序与网页缓存"), value: formatBytes((storageUsage?.miniPrograms?.logicalBytes ?? 0) + (storageUsage?.webCache?.logicalBytes ?? 0)))
                    }

                    Section(AppLanguage.text("三、设备与网络状态")) {
                        LabeledContent(AppLanguage.text("设备类型"), value: UIDevice.current.model)
                        LabeledContent(AppLanguage.text("系统版本"), value: "iOS \(UIDevice.current.systemVersion)")
                        LabeledContent(AppLanguage.text("连接状态"), value: workspace?.connectionTitle ?? AppLanguage.text("离线演示"))
                        LabeledContent(AppLanguage.text("直连网络"), value: workspace?.directNetworkAvailable == false ? AppLanguage.text("不可用") : AppLanguage.text("正常"))
                    }

                    Section(AppLanguage.text("四、权限授权清单")) {
                        if miniProgramGrants.isEmpty {
                            Text(AppLanguage.text("暂无已授权小程序记录"))
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(miniProgramGrants) { app in
                                let active = app.scopes.filter(\.allowed).map(\.title)
                                LabeledContent(app.title, value: active.isEmpty ? "无有效授权" : active.joined(separator: "、"))
                            }
                        }
                    }

                    Section(AppLanguage.text("导出清单")) {
                        ShareLink(item: exportJSONString, preview: SharePreview(AppLanguage.text("小而美个人信息收集清单.json"))) {
                            Label(AppLanguage.text("导出 / 分享 JSON 清单"), systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = exportJSONString
                            copiedNotice = true
                        } label: {
                            Label(AppLanguage.text("复制 JSON 文本"), systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .navigationTitle(AppLanguage.text("个人信息收集清单"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .task { await loadInventory() }
            .alert(AppLanguage.text("已复制"), isPresented: $copiedNotice) {
                Button(AppLanguage.text("好"), role: .cancel) {}
            } message: {
                Text(AppLanguage.text("脱敏后的个人信息清单 JSON 已复制到剪贴板。"))
            }
        }
    }

    private func loadInventory() async {
        loading = true
        defer { loading = false }
        if let workspace, workspace.phase == .connected {
            if case .success(let reply) = await workspace.callMobileFeature("get_own_profile") {
                profile = reply.ownProfile
            }
        }
        if let workspace, let store {
            storageUsage = await workspace.localStorageUsage(in: store)
        }
        miniProgramGrants = AuthorizationManagerSheet.scanMiniProgramGrants(account: workspace?.account, titleByAppID: [:])
    }

    private func masked(_ mobile: String) -> String {
        let trimmed = mobile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 7 else { return trimmed }
        return "\(trimmed.prefix(3))****\(trimmed.suffix(4))"
    }

    private func formatFootprint(_ fp: LocalStorageFootprint?) -> String {
        guard let fp else { return "0 B" }
        return formatBytes(fp.logicalBytes)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}

// MARK: - 帮助与反馈 & 投诉举报

@MainActor
struct HelpFeedbackAndReportSheet: View {
    let workspace: NativeWorkspace?

    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var checkResults: [(title: String, detail: String, ok: Bool)] = []
    @State private var webHelpURL: URL?
    @State private var showReportSheet = false
    @State private var copiedLogs = false

    private struct FAQCategory: Identifiable {
        let id: String
        let title: String
        let items: [(q: String, a: String)]
    }

    private let faqs: [FAQCategory] = [
        .init(id: "conn", title: "连接与多端登录", items: [
            ("如何保持后台稳定接收消息？", "请在「设置 -> 消息通知」开启“后台无声保活推送”，并确保系统通知权限已允许。"),
            ("如何查看或管理已登录的桌面端？", "在「设置 -> 多端在线设备」中可查看已登录的电脑/iPad 设备，支持一键静音手机或下线指定设备。")
        ]),
        .init(id: "msg", title: "聊天、媒体与深度清理", items: [
            ("深度清理会删除聊天记录吗？", "不会。「深度清理」仅删除本机缓存的原图、原视频与临时文件，文字聊天记录完整保留。"),
            ("隐藏的会话如何恢复查看？", "在「设置 -> 隐藏会话管理」或通过全局搜索/Spotlight 点击该联系人即可恢复打开。")
        ]),
        .init(id: "care", title: "关怀模式与听障助听", items: [
            ("如何开启点击朗读和一键通话？", "在「设置 -> 外观」中开启“点击消息朗读文字”，或使用“关怀一键通话”为家人添加大字高对比呼叫卡片。"),
            ("听障助听模式如何使用？", "在「设置 -> 听障助听模式」中可开启实时语音转大号字幕、分贝条监测与面对面大字卡片。")
        ])
    ]

    private var diagnosticLogText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        let checkSummary = checkResults.map { "[\($0.ok ? "OK" : "WARN")] \($0.title): \($0.detail)" }.joined(separator: "\n")
        return """
        === 小而美诊断日志（已脱敏） ===
        时间: \(ISO8601DateFormatter().string(from: Date()))
        版本: \(version) (\(build))
        系统: iOS \(UIDevice.current.systemVersion) (\(UIDevice.current.model))
        账号状态: \(workspace?.connectionTitle ?? "离线")
        网络状态: \(workspace?.directNetworkAvailable == false ? "离线" : "可用")
        正在同步: \(workspace?.syncing == true ? "是" : "否")
        诊断代码: \(workspace?.receiveDiagnostic ?? "无")
        自检结果:
        \(checkSummary.isEmpty ? "尚未执行自检" : checkSummary)
        """
    }

    var body: some View {
        NavigationStack {
            List {
                Section(AppLanguage.text("常见问题")) {
                    ForEach(faqs) { category in
                        DisclosureGroup(category.title) {
                            ForEach(category.items, id: \.q) { qa in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(qa.q)
                                        .font(.subheadline.weight(.semibold))
                                    Text(qa.a)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        Task { await runSelfCheck() }
                    } label: {
                        HStack {
                            Label(AppLanguage.text("一键连接与同步状态自检"), systemImage: "stethoscope")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(checking)

                    ForEach(checkResults, id: \.title) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(item.ok ? .green : .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).font(.subheadline.weight(.medium))
                                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(AppLanguage.text("诊断与自检"))
                }

                Section(AppLanguage.text("日志与官方支持")) {
                    ShareLink(item: diagnosticLogText, preview: SharePreview(AppLanguage.text("小而美诊断日志.txt"))) {
                        Label(AppLanguage.text("导出脱敏诊断日志"), systemImage: "square.and.arrow.up")
                    }
                    Button {
                        UIPasteboard.general.string = diagnosticLogText
                        copiedLogs = true
                    } label: {
                        Label(AppLanguage.text("复制诊断日志"), systemImage: "doc.on.doc")
                    }
                    Button {
                        webHelpURL = URL(string: "https://kf.qq.com/touch/product/wechat_app.html")
                    } label: {
                        Label(AppLanguage.text("打开微信官方帮助中心"), systemImage: "safari")
                    }
                    Button {
                        showReportSheet = true
                    } label: {
                        Label(AppLanguage.text("投诉 / 举报违规内容"), systemImage: "exclamationmark.bubble")
                    }
                }
            }
            .navigationTitle(AppLanguage.text("帮助与反馈"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .sheet(item: $webHelpURL) { url in
                WeChatWebViewerSheet(initialURL: url, workspace: workspace, initialTitle: AppLanguage.text("微信帮助中心"))
            }
            .sheet(isPresented: $showReportSheet) {
                ReportViolationSheet(workspace: workspace)
            }
            .alert(AppLanguage.text("已复制"), isPresented: $copiedLogs) {
                Button(AppLanguage.text("好"), role: .cancel) {}
            } message: {
                Text(AppLanguage.text("脱敏诊断日志已复制到剪贴板。"))
            }
        }
    }

    private func runSelfCheck() async {
        checking = true
        defer { checking = false }
        var items: [(String, String, Bool)] = []

        if let workspace {
            items.append(("连接状态", workspace.connectionTitle, workspace.phase == .connected))
            items.append(("网络可达性", workspace.directNetworkAvailable == false ? "当前不可用" : "网络正常", workspace.directNetworkAvailable != false))
            let inboxOpen = workspace.inbox?.hasOpenLiveInbox == true
            items.append(("收件箱数据库", inboxOpen ? "已解锁并就绪" : "尚未打开", inboxOpen))
            if let diag = workspace.receiveDiagnostic, !diag.isEmpty {
                let code = workspace.inbox?.lastReceiveCode
                let detail: String
                let healthy: Bool
                switch code {
                case .empty:
                    detail = String(localized: "同步正常，暂无新消息（\(diag)）")
                    healthy = true
                case .saved:
                    detail = String(localized: "同步正常，已接收新消息（\(diag)）")
                    healthy = true
                case .replay:
                    detail = String(localized: "同步正常，消息已去重（\(diag)）")
                    healthy = true
                case .more:
                    detail = String(localized: "同步进行中，正在续传剩余消息（\(diag)）")
                    healthy = true
                case nil:
                    healthy = diag.hasPrefix("SYNC-EMPTY") || diag.hasPrefix("SYNC-SAVED") || diag.hasPrefix("SYNC-REPLAY") || diag.hasPrefix("SYNC-MORE")
                    detail = healthy ? String(localized: "同步正常（\(diag)）") : diag
                default:
                    detail = diag
                    healthy = false
                }
                items.append(("同步诊断代码", detail, healthy))
            } else if workspace.phase == .connected {
                items.append(("消息同步状态", String(localized: "长连已就绪，等待同步"), true))
            }
        } else {
            items.append(("账号配置", "当前为未配置或离线演示模式", false))
        }

        let notif = try? await MessageNotificationAccess.read()
        items.append(("系统通知权限", notif?.canTest == true ? "已授权" : "未授权横幅/声音", notif?.canTest == true))

        if let home = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let avail = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage {
            let formatted = ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
            items.append(("设备可用磁盘空间", formatted, avail > 200 * 1024 * 1024))
        }

        checkResults = items
    }
}

struct ViolationReportRecord: Identifiable, Codable, Sendable {
    let id: UUID
    let category: String
    let targetTitle: String?
    let targetID: String?
    let details: String
    let createdAt: Date
}

enum ViolationReportStore {
    private static func fileURL(account: String?) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("ViolationReports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = (account?.isEmpty == false ? account! : "offline")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return dir.appendingPathComponent("\(key).json")
    }

    static func load(account: String?) -> [ViolationReportRecord] {
        guard let data = try? Data(contentsOf: fileURL(account: account)),
              let rows = try? JSONDecoder().decode([ViolationReportRecord].self, from: data) else {
            return []
        }
        return rows.sorted { $0.createdAt > $1.createdAt }
    }

    static func save(_ record: ViolationReportRecord, account: String?) {
        var rows = load(account: account)
        rows.insert(record, at: 0)
        if let encoded = try? JSONEncoder().encode(Array(rows.prefix(50))) {
            try? encoded.write(to: fileURL(account: account), options: .atomic)
        }
    }
}

@MainActor
struct ReportViolationSheet: View {
    var workspace: NativeWorkspace? = nil
    var targetTitle: String? = nil
    var targetID: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var category: Category = .spam
    @State private var details = ""
    @State private var history: [ViolationReportRecord] = []
    @State private var submittedAlert = false
    @State private var officialReportURL: URL?

    private enum Category: String, CaseIterable, Identifiable {
        case fraud = "欺诈 / 诈骗钱财"
        case spam = "骚扰 / 垃圾营销"
        case illegal = "违法违规内容"
        case impersonate = "仿冒他人 / 侵权"
        case maliciousApp = "恶意链接 / 小程序"
        case other = "其他违规行为"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let targetTitle, !targetTitle.isEmpty {
                    Section(AppLanguage.text("投诉对象")) {
                        LabeledContent(AppLanguage.text("名称"), value: targetTitle)
                        if let targetID, targetID != targetTitle {
                            LabeledContent(AppLanguage.text("账号标识"), value: targetID)
                        }
                    }
                }

                Section(AppLanguage.text("选择违规类型")) {
                    Picker(AppLanguage.text("违规类型"), selection: $category) {
                        ForEach(Category.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Section(AppLanguage.text("违规描述与证据说明")) {
                    TextEditor(text: $details)
                        .frame(minHeight: 110)
                }

                Section {
                    Button {
                        let record = ViolationReportRecord(
                            id: UUID(),
                            category: category.rawValue,
                            targetTitle: targetTitle,
                            targetID: targetID,
                            details: details.trimmingCharacters(in: .whitespacesAndNewlines),
                            createdAt: Date()
                        )
                        ViolationReportStore.save(record, account: workspace?.account)
                        history = ViolationReportStore.load(account: workspace?.account)
                        details = ""
                        submittedAlert = true
                    } label: {
                        Label(AppLanguage.text("提交本地投诉留存记录"), systemImage: "checkmark.seal.fill")
                    }
                    .disabled(details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button {
                        officialReportURL = URL(string: "https://weixin110.qq.com/")
                    } label: {
                        Label(AppLanguage.text("前往微信官方安全投诉页 (weixin110)"), systemImage: "safari")
                    }
                }

                if !history.isEmpty {
                    Section(AppLanguage.text("本地投诉留存记录 (\(history.count))")) {
                        ForEach(history.prefix(10)) { row in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(row.category).font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Text(row.createdAt, format: .dateTime.month().day().hour().minute())
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if let target = row.targetTitle, !target.isEmpty {
                                    Text(AppLanguage.text("对象：\(target)"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Text(row.details)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle(AppLanguage.text("投诉与举报"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .onAppear {
                history = ViolationReportStore.load(account: workspace?.account)
            }
            .sheet(item: $officialReportURL) { url in
                WeChatWebViewerSheet(initialURL: url, workspace: workspace, initialTitle: AppLanguage.text("微信安全中心投诉"))
            }
            .alert(AppLanguage.text("投诉记录已保存"), isPresented: $submittedAlert) {
                Button(AppLanguage.text("好"), role: .cancel) {}
            } message: {
                Text(AppLanguage.text("投诉内容已加密归档在本机，您也可继续跳转微信官方安全中心提交在线核查。"))
            }
        }
    }
}

// MARK: - 系统 Share Extension 接入引导

struct ShareIntakePayload: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var mode: String?
    var title: String?
    var text: String?
    var urlString: String?
    var imagePath: String?

    var combinedText: String {
        [title, text, urlString]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

@MainActor
private struct ShareExtensionIntakeSheet: View {
    let payload: ShareIntakePayload
    let workspace: NativeWorkspace?
    let store: DemoStore
    let onOpenPeer: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showFriendPicker = false
    @State private var showMoments = false
    @State private var showFavorites = false
    @State private var statusNotice: String?
    @State private var previewImage: UIImage?

    var body: some View {
        NavigationStack {
            List {
                Section(AppLanguage.text("接收到的分享内容")) {
                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    let text = payload.combinedText
                    if !text.isEmpty {
                        Text(text)
                            .font(.body)
                    } else if previewImage == nil && XiaoeMeiSharedBridge.validatedSharedImageURL(for: payload.imagePath) == nil {
                        Text(AppLanguage.text("未检测到分享的文字、链接或图片内容。"))
                            .foregroundStyle(.secondary)
                    }
                }

                Section(AppLanguage.text("选择分享去向")) {
                    Button {
                        showFriendPicker = true
                    } label: {
                        Label(AppLanguage.text("发送给好友或群聊"), systemImage: "paperplane.fill")
                    }
                    .disabled(workspace == nil)

                    Button {
                        if let workspace {
                            let text = payload.combinedText
                            if !text.isEmpty {
                                workspace.momentsFeed.draft.text = text
                            }
                            showMoments = true
                        }
                    } label: {
                        Label(AppLanguage.text("发朋友圈"), systemImage: "camera.aperture")
                    }
                    .disabled(workspace == nil)

                    Button {
                        if !payload.combinedText.isEmpty {
                            UIPasteboard.general.string = payload.combinedText
                        }
                        showFavorites = true
                    } label: {
                        Label(AppLanguage.text("存为笔记 / 收藏"), systemImage: "note.text.badge.plus")
                    }
                    .disabled(workspace == nil)
                }

                if let statusNotice {
                    Section {
                        Text(statusNotice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle(AppLanguage.text("来自系统分享"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .sheet(isPresented: $showFriendPicker) {
                if let workspace {
                    ContactCardPickerSheet(store: store, workspace: workspace) { contact in
                        let text = payload.combinedText
                        if !text.isEmpty {
                            let draft = ConversationComposerDraft(text: text, quote: nil, mentions: [], mentionEveryone: false)
                            _ = store.writeComposerDraft(draft, in: contact.id, expectedRevision: store.savedComposerDraft(in: contact.id)?.revision)
                        }
                        onOpenPeer(contact.id)
                    }
                }
            }
            .sheet(isPresented: $showMoments) {
                if let workspace {
                    NavigationStack {
                        MomentsPanel(workspace: workspace)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(AppLanguage.text("关闭")) { showMoments = false }
                                }
                            }
                    }
                }
            }
            .sheet(isPresented: $showFavorites) {
                if let workspace {
                    NavigationStack {
                        CloudFavoritesPanel(workspace: workspace, inbox: store)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(AppLanguage.text("关闭")) { showFavorites = false }
                                }
                            }
                    }
                }
            }
            .task(id: payload.id) {
                if let url = XiaoeMeiSharedBridge.validatedSharedImageURL(for: payload.imagePath) {
                    previewImage = XiaoeMeiSharedBridge.downsampledPreviewImage(at: url)
                } else {
                    previewImage = nil
                }
            }
            .onDisappear {
                previewImage = nil
                XiaoeMeiSharedBridge.removeSharedImage(at: payload.imagePath)
                XiaoeMeiSharedBridge.pruneStaleShareImages()
            }
        }
    }
}

// MARK: - 系统专注模式同步 (INFocusStatusCenter)

@MainActor
@Observable
final class FocusModeSyncManager {
    static let shared = FocusModeSyncManager()

    private let enabledKey = "xiaomei.notifications.followFocusMode.v1"

    var followFocusModeEnabled: Bool {
        didSet { UserDefaults.standard.set(followFocusModeEnabled, forKey: enabledKey) }
    }
    private(set) var authorizationStatus: INFocusStatusAuthorizationStatus = .notDetermined
    private(set) var isSystemFocused = false

    var shouldSilenceNotifications: Bool {
        followFocusModeEnabled && authorizationStatus == .authorized && isSystemFocused
    }

    var statusSummary: String {
        switch authorizationStatus {
        case .authorized:
            return isSystemFocused ? AppLanguage.text("系统当前处于专注模式（已自动静音提醒）") : AppLanguage.text("系统未开启专注模式")
        case .denied:
            return AppLanguage.text("未授权读取系统专注模式")
        case .restricted:
            return AppLanguage.text("专注模式访问受限")
        case .notDetermined:
            return AppLanguage.text("尚未申请读取专注模式状态")
        @unknown default:
            return AppLanguage.text("未知专注状态")
        }
    }

    private init() {
        self.followFocusModeEnabled = UserDefaults.standard.bool(forKey: enabledKey)
        refreshStatus()
    }

    func refreshStatus() {
        let center = INFocusStatusCenter.default
        authorizationStatus = center.authorizationStatus
        isSystemFocused = center.focusStatus.isFocused ?? false
    }

    func requestAuthorization() {
        INFocusStatusCenter.default.requestAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.authorizationStatus = status
                self.isSystemFocused = INFocusStatusCenter.default.focusStatus.isFocused ?? false
            }
        }
    }
}

// MARK: - 共享小组件数据桥 & Share Extension 载荷桥

enum XiaoeMeiSharedBridge {
    static let appGroupID = "group.dev.agentwechat.xiaomei"
    static let widgetSnapshotFilename = "widget_snapshot.json"
    static let sharePayloadFilename = "pending_share_payload.json"
    static let shareImagePrefix = "share_image_"

    static var sharedContainerURL: URL {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return groupURL
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let fallback = base.appendingPathComponent("XiaoeMeiSharedBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    static var widgetSnapshotURL: URL {
        sharedContainerURL.appendingPathComponent(widgetSnapshotFilename)
    }

    static var sharePayloadURL: URL {
        sharedContainerURL.appendingPathComponent(sharePayloadFilename)
    }

    struct WidgetSnapshotPayload: Codable, Sendable {
        struct UnreadPreview: Codable, Sendable {
            let peerID: String
            let title: String
            let unreadCount: Int
            let preview: String
            let timestamp: TimeInterval
        }

        let account: String
        let totalUnread: Int
        let recentUnreads: [UnreadPreview]
        let todaySteps: Int
        let updatedAt: TimeInterval
    }

    @MainActor
    static func syncWidgetSnapshot(store: DemoStore, account: String, totalUnread: Int, todaySteps: Int) {
        let listing = store.conversationListing("", categories: [])
        let unreadChats = listing.chats.filter {
            store.unread(in: $0.id) > 0 && !HiddenConversationsStore.shared.isHidden($0.id)
        }
        let previews: [WidgetSnapshotPayload.UnreadPreview] = unreadChats.prefix(3).map { chat in
            let latest = listing.latest[chat.id]
            let previewText = latest.map { store.sessionPreviewText(for: $0, in: chat) } ?? ""
            return WidgetSnapshotPayload.UnreadPreview(
                peerID: chat.id,
                title: store.currentTitle(chat),
                unreadCount: store.unread(in: chat.id),
                preview: String(previewText.prefix(80)),
                timestamp: latest?.date.timeIntervalSince1970 ?? Date().timeIntervalSince1970
            )
        }
        let payload = WidgetSnapshotPayload(
            account: account,
            totalUnread: totalUnread,
            recentUnreads: previews,
            todaySteps: todaySteps,
            updatedAt: Date().timeIntervalSince1970
        )
        let targetURL = widgetSnapshotURL
        Task.detached(priority: .utility) {
            if let encoded = try? JSONEncoder().encode(payload) {
                try? encoded.write(to: targetURL, options: .atomic)
            }
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        }
    }

    static func validatedSharedImageURL(for rawPath: String?) -> URL? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let candidate = URL(fileURLWithPath: rawPath).standardizedFileURL
        let container = sharedContainerURL.standardizedFileURL
        let name = candidate.lastPathComponent
        guard name.hasPrefix(shareImagePrefix),
              name.hasSuffix(".jpg"),
              candidate.deletingLastPathComponent().path == container.path,
              FileManager.default.fileExists(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    static func downsampledPreviewImage(at url: URL, maxPixelSize: Int = 960) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: max(128, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    static func removeSharedImage(at rawPath: String?) {
        guard let validURL = validatedSharedImageURL(for: rawPath) else { return }
        try? FileManager.default.removeItem(at: validURL)
    }

    static func pruneStaleShareImages(maxAge: TimeInterval = 24 * 3600, keeping keepPath: String? = nil) {
        let fm = FileManager.default
        let dir = sharedContainerURL
        let keepStandardized = keepPath.flatMap { validatedSharedImageURL(for: $0)?.path }
        let now = Date()
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix(shareImagePrefix), name.hasSuffix(".jpg") else { continue }
            if let keepStandardized, url.standardizedFileURL.path == keepStandardized {
                continue
            }
            if maxAge > 0,
               let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(modDate) < maxAge {
                continue
            }
            try? fm.removeItem(at: url)
        }
    }

    static func resolveSharePayload(queryItems: [String: String]) -> ShareIntakePayload {
        if let data = try? Data(contentsOf: sharePayloadURL),
           var diskPayload = try? JSONDecoder().decode(ShareIntakePayload.self, from: data) {
            try? FileManager.default.removeItem(at: sharePayloadURL)
            if diskPayload.mode == nil { diskPayload.mode = queryItems["mode"] }
            diskPayload.imagePath = validatedSharedImageURL(for: diskPayload.imagePath)?.path
            return diskPayload
        }
        return ShareIntakePayload(
            mode: queryItems["mode"],
            title: queryItems["title"],
            text: queryItems["text"],
            urlString: queryItems["url"],
            imagePath: validatedSharedImageURL(for: queryItems["imagePath"])?.path
        )
    }
}

// MARK: - CoreSpotlight 联系人与群聊索引

@MainActor
final class SpotlightConversationIndexer {
    static let shared = SpotlightConversationIndexer()
    nonisolated static let domainIdentifier = "dev.agentwechat.xiaomei.conversation"
    nonisolated private static let identifierPrefix = "xmchat|"

    private var lastSignature: String?
    private var indexingTask: Task<Void, Never>?

    private init() {}

    static func peerID(from uniqueIdentifier: String) -> String? {
        guard uniqueIdentifier.hasPrefix(identifierPrefix) else { return nil }
        let raw = String(uniqueIdentifier.dropFirst(identifierPrefix.count))
        return raw.isEmpty ? nil : raw
    }

    func scheduleIndex(store: DemoStore, account: String) {
        let listing = store.conversationListing("", categories: [])
        var seen = Set<String>()
        var items: [(id: String, title: String, isGroup: Bool)] = []
        items.reserveCapacity(250)

        for chat in listing.chats {
            guard !HiddenConversationsStore.shared.isHidden(chat.id),
                  seen.insert(chat.id).inserted else { continue }
            items.append((chat.id, store.currentTitle(chat), chat.group))
            if items.count >= 250 { break }
        }

        let signature = "\(account)|\(items.count)|\(items.prefix(12).map(\.id).joined(separator: ","))"
        guard signature != lastSignature else { return }
        lastSignature = signature

        indexingTask?.cancel()
        indexingTask = Task.detached(priority: .utility) {
            let searchableItems = items.map { entry -> CSSearchableItem in
                let attrs = CSSearchableItemAttributeSet(contentType: .contact)
                attrs.title = entry.title
                attrs.displayName = entry.title
                attrs.contentDescription = entry.isGroup
                    ? "小而美群聊 · \(entry.id)"
                    : "小而美联系人 · \(entry.id)"
                attrs.keywords = [entry.title, entry.id]
                return CSSearchableItem(
                    uniqueIdentifier: Self.identifierPrefix + entry.id,
                    domainIdentifier: Self.domainIdentifier,
                    attributeSet: attrs
                )
            }
            let index = CSSearchableIndex.default()
            try? await index.deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
            guard !Task.isCancelled, !searchableItems.isEmpty else { return }
            try? await index.indexSearchableItems(searchableItems)
        }
    }
}

// MARK: - 深链路由器与 Siri / 快捷指令 (AppIntents)

@MainActor
@Observable
final class XiaoeMeiDeepLinkRouter {
    static let shared = XiaoeMeiDeepLinkRouter()

    var pendingURL: URL?
    var pendingPeerID: String?

    private init() {}

    func enqueue(url: URL) {
        pendingURL = url
    }

    func openPeer(_ peerID: String) {
        pendingPeerID = peerID
    }
}

@available(iOS 16.0, *)
struct OpenScanIntent: AppIntent {
    static let title: LocalizedStringResource = "打开扫一扫"
    static let description = IntentDescription("使用小而美扫一扫识别二维码")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            if let url = URL(string: "xiaomei://scan") {
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct OpenMyQRIntent: AppIntent {
    static let title: LocalizedStringResource = "打开我的二维码"
    static let description = IntentDescription("展示我的小而美二维码名片")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            if let url = URL(string: "xiaomei://myqr") {
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct OpenWeRunIntent: AppIntent {
    static let title: LocalizedStringResource = "打开微信运动"
    static let description = IntentDescription("查看今日步数与微信运动排行榜")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            if let url = URL(string: "xiaomei://werun") {
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct OpenTingIntent: AppIntent {
    static let title: LocalizedStringResource = "打开听一听"
    static let description = IntentDescription("打开小而美听一听音频与音乐")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            if let url = URL(string: "xiaomei://ting") {
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct OpenMiniProgramDesktopIntent: AppIntent {
    static let title: LocalizedStringResource = "打开小程序桌面"
    static let description = IntentDescription("打开小而美最近使用的小程序抽屉")
    static var openAppWhenRun: Bool { true }

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            if let url = URL(string: "xiaomei://desktop") {
                XiaoeMeiDeepLinkRouter.shared.enqueue(url: url)
            }
        }
        return .result()
    }
}

@available(iOS 16.0, *)
struct XiaoeMeiAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenScanIntent(),
            phrases: ["用\(.applicationName)扫一扫", "打开\(.applicationName)扫一扫"],
            shortTitle: "扫一扫",
            systemImageName: "qrcode.viewfinder"
        )
        AppShortcut(
            intent: OpenMyQRIntent(),
            phrases: ["打开\(.applicationName)我的二维码", "查看\(.applicationName)二维码"],
            shortTitle: "我的二维码",
            systemImageName: "qrcode"
        )
        AppShortcut(
            intent: OpenWeRunIntent(),
            phrases: ["打开\(.applicationName)微信运动", "查看\(.applicationName)步数"],
            shortTitle: "微信运动",
            systemImageName: "figure.walk"
        )
        AppShortcut(
            intent: OpenTingIntent(),
            phrases: ["用\(.applicationName)听一听", "打开\(.applicationName)听一听"],
            shortTitle: "听一听",
            systemImageName: "headphones"
        )
        AppShortcut(
            intent: OpenMiniProgramDesktopIntent(),
            phrases: ["打开\(.applicationName)小程序桌面", "打开\(.applicationName)小程序"],
            shortTitle: "小程序桌面",
            systemImageName: "app.dashed"
        )
    }
}
