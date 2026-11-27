import CryptoKit
import Foundation

enum LocalAutomationMetric: String, CaseIterable {
    case unreadMessages, sendsToReview, syncEventsToReview, prunedSyncEvents
}

struct LocalAutomationGrant {
    let defaults: UserDefaults

    private func key(_ account: String) -> String {
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return "xiaomei.shortcuts.local-counts.v1." + digest
    }

    func allows(_ account: String) -> Bool {
        defaults.object(forKey: key(account)) as? Bool == true
    }

    func set(_ allowed: Bool, for account: String) {
        if allowed { defaults.set(true, forKey: key(account)) }
        else { defaults.removeObject(forKey: key(account)) }
    }
}

enum LocalAutomationError: LocalizedError, Equatable {
    case notConfigured, notAllowed, requiresUnlock, unavailable

    var errorDescription: String? {
        switch self {
        case .notConfigured: String(localized: "小而美未配置真实账号。")
        case .notAllowed: String(localized: "请先在小而美的「设置 → 快捷指令」中允许此账号读取本机计数。")
        case .requiresUnlock: String(localized: "请解锁这台 iPhone 后再读取本机计数。")
        case .unavailable: String(localized: "本机计数暂不可用，不会尝试同步或登录。")
        }
    }
}

/// Pure read of one account's last committed state. Permission is checked
/// before opening the protected snapshot; no DemoStore is opened or recovered.
enum LocalAutomation {
    static func read(_ metric: LocalAutomationMetric, account: String?, unlocked: Bool,
                     grant: LocalAutomationGrant, logoutFenced: () throws -> Bool,
                     load: () throws -> Data?) throws -> Int {
        guard let account, (1...256).contains(account.utf8.count) else { throw LocalAutomationError.notConfigured }
        guard unlocked else { throw LocalAutomationError.requiresUnlock }
        guard grant.allows(account) else { throw LocalAutomationError.notAllowed }
        do {
            guard try !logoutFenced() else { throw LocalAutomationError.notAllowed }
            guard let data = try load() else { throw LocalAutomationError.unavailable }
            let snapshot = try JSONDecoder().decode(InboxSnapshot.self, from: data)
            try snapshot.validate(for: account)
            switch metric {
            case .unreadMessages: return snapshot.unread.values.reduce(0, +)
            case .sendsToReview:
                return snapshot.messages.lazy.compactMap(\.delivery).filter { row in
                    // A saved in-flight record cannot establish a final outcome.
                    [.queued, .submitting, .rejected, .notSubmitted, .needsReview].contains(row.phase)
                }.count
            case .syncEventsToReview:
                guard let journal = snapshot.syncJournal else { return 0 }
                return journal.events.count { $0.id > journal.bookmark }
            case .prunedSyncEvents:
                guard let journal = snapshot.syncJournal else { return 0 }
                return Int(clamping: journal.replay().discarded)
            }
        } catch let error as LocalAutomationError {
            throw error
        } catch {
            throw LocalAutomationError.unavailable
        }
    }
}

#if os(iOS)
import AppIntents
import SwiftUI
import UIKit

extension LocalAutomationMetric: AppEnum {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "本机计数类型")
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .unreadMessages: "未读消息",
        .sendsToReview: "需核对的发送",
        .syncEventsToReview: "待回看的同步事件",
        .prunedSyncEvents: "已清理的待回看事件"
    ]
}

struct ReadLocalAutomationCount: AppIntent {
    static var title: LocalizedStringResource = "读取本机计数"
    static var description = IntentDescription("读取最近一次保存的计数。不联网，不传出消息正文。")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    static var openAppWhenRun: Bool { false }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "计数类型", default: .unreadMessages)
    var metric: LocalAutomationMetric

    static var parameterSummary: some ParameterSummary {
        Summary("读取本机\(\.$metric)计数")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        let count = try NativeWorkspace.readLocalAutomationCount(metric,
                                                                 unlocked: UIApplication.shared.isProtectedDataAvailable)
        return .result(value: count)
    }
}

struct XiaoeMeiShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ReadLocalAutomationCount(),
                    phrases: ["读取\(.applicationName)的本机计数"],
                    shortTitle: "本机计数", systemImageName: "number.circle")
    }
}

@MainActor
struct LocalAutomationSettings: View {
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var allowed = false
    @State private var confirm = false
    @State private var unavailable = false

    var body: some View {
        Form {
            Section {
                LabeledContent(String(localized: "读取权限"), value: allowed ? String(localized: "已允许") : String(localized: "未允许"))
                if allowed {
                    Button("关闭计数读取", role: .destructive) {
                        allowed = workspace.setLocalAutomationGrant(false)
                    }
                } else {
                    Button(String(localized: "允许读取本机计数")) { confirm = true }
                        .disabled(scene != .active || workspace.phase != .connected)
                    if workspace.phase != .connected {
                        Text("首次授权前，请先连接这个微信账号。").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("授权后，即使小而美未连接，解锁的 iPhone 也可读取这个账号最后保存的计数。你可以在这里随时关闭。")
            }
            Section("在快捷指令中使用") {
                Label("添加「小而美 → 读取本机计数」动作", systemImage: "square.stack")
                Text("可选未读、需核对的发送、待回看的同步事件，以及已清理的待回看事件。动作不返回账号、联系人或消息正文，也不会执行同步、发送或标记已读。")
                    .foregroundStyle(.secondary)
                Label("添加「准备文字草稿」动作", systemImage: "square.and.pencil")
                Text("将文字交给小而美前台核对。可提供精确会话 ID，或在小而美内选择；仍须确认发送。此动作不需要开启读取权限。")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("快捷指令")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { allowed = workspace.localAutomationGranted }
        .onChange(of: workspace.phase) { allowed = workspace.localAutomationGranted }
        .onChange(of: scene) { if scene == .active { allowed = workspace.localAutomationGranted } }
        .confirmationDialog("允许快捷指令读取此账号的本机计数？", isPresented: $confirm, titleVisibility: .visible) {
            Button("允许读取") {
                guard scene == .active else { return }
                allowed = workspace.setLocalAutomationGrant(true)
                unavailable = !allowed
            }
        } message: {
            Text("得到的数字可用于快捷指令里的后续动作。不会提供消息正文或执行微信操作。")
        }
        .alert("未能开启", isPresented: $unavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认本机存储可用、账号当前已连接且没有待处理的退出记录。")
        }
    }
}
#endif
