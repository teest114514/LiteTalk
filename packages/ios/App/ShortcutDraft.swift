import Foundation
import Observation

enum ShortcutDraftError: LocalizedError, Equatable {
    case invalidText, invalidRecipient, anotherDraft

    var errorDescription: String? {
        switch self {
        case .invalidText: String(localized: "请输入非空文字，最多 4,096 字节。")
        case .invalidRecipient: String(localized: "收件人必须是完整的会话 ID。也可以留空，到小而美内选择。")
        case .anotherDraft: String(localized: "小而美已有一份待确认的草稿。请先处理它。")
        }
    }
}

/// Process memory only. A Shortcut can stage text but cannot read existing
/// drafts, resolve recipients, queue a send, or call the protocol driver.
@MainActor
@Observable
final class ShortcutDraftInbox {
    static let shared = ShortcutDraftInbox()
    static let lifetime: Duration = .seconds(180)

    enum Origin: Equatable { case shortcut, summary }

    struct Draft: Identifiable {
        let id = UUID()
        let account: String
        let text: String
        let requestedRecipient: String?
        let deadline: ContinuousClock.Instant
        let origin: Origin
        let permitsSource: @MainActor () -> Bool
    }

    struct Review: Equatable {
        fileprivate let id: UUID
        fileprivate let account: String
        let recipient: String
        let text: String
    }

    private(set) var draft: Draft?

    static func normalizedText(_ text: String) -> String? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...4096).contains(cleaned.utf8.count) && !cleaned.utf8.contains(0) ? cleaned : nil
    }

    static func validRecipient(_ id: String, account: String) -> Bool {
        DirectoryCache.validID(id) && DirectoryCache.validLabel(id) && id.lowercased() != account.lowercased()
    }

    @discardableResult
    func stage(_ text: String, recipient: String?, account: String?, unlocked: Bool,
               origin: Origin = .shortcut, now: ContinuousClock.Instant = .now,
               permitsSource: @escaping @MainActor () -> Bool = { true }) throws -> UUID {
        guard let account, (1...256).contains(account.utf8.count) else { throw LocalAutomationError.notConfigured }
        guard unlocked else { throw LocalAutomationError.requiresUnlock }
        guard let text = Self.normalizedText(text), permitsSource() else { throw ShortcutDraftError.invalidText }
        let recipient = recipient?.isEmpty == false ? recipient : nil
        if let recipient, !Self.validRecipient(recipient, account: account) { throw ShortcutDraftError.invalidRecipient }
        if let pending = draft, pending.deadline > now, pending.permitsSource() {
            guard pending.account == account, pending.requestedRecipient == recipient, pending.text == text,
                  pending.origin == origin else {
                throw ShortcutDraftError.anotherDraft
            }
            return pending.id
        }
        let next = Draft(account: account, text: text, requestedRecipient: recipient,
                         deadline: now.advanced(by: Self.lifetime), origin: origin, permitsSource: permitsSource)
        draft = next
        return next.id
    }

    func cancel(_ id: UUID) {
        if draft?.id == id { draft = nil }
    }

    func expire(_ id: UUID, now: ContinuousClock.Instant = .now) {
        if let draft, draft.id == id, draft.deadline <= now { cancel(id) }
    }

    func review(_ id: UUID, account: String, recipient: String, text: String,
                now: ContinuousClock.Instant = .now) -> Review? {
        guard let draft, draft.id == id, draft.deadline > now, draft.account == account, draft.permitsSource(),
              Self.validRecipient(recipient, account: account),
              draft.requestedRecipient == nil || draft.requestedRecipient == recipient,
              let text = Self.normalizedText(text) else { return nil }
        return .init(id: id, account: account, recipient: recipient, text: text)
    }

    /// Consume exactly once after the existing outbox durably saves a row.
    /// A pre-submit disk failure leaves the foreground editor available.
    func queue(_ review: Review, account: String, now: ContinuousClock.Instant = .now,
               permits: (String) -> Bool, save: (String, String) -> MessageKey?) -> MessageKey? {
        guard self.review(review.id, account: account, recipient: review.recipient, text: review.text, now: now) == review,
              permits(review.recipient), let key = save(review.text, review.recipient) else { return nil }
        cancel(review.id)
        return key
    }
}

#if os(iOS)
import AppIntents
import SwiftUI
import UIKit

struct PrepareShortcutText: AppIntent {
    static var title: LocalizedStringResource = "准备文字草稿"
    static var description = IntentDescription("打开小而美核对文字草稿和收件人。不会自动发送。")
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }
    static var openAppWhenRun: Bool { true }
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @Parameter(title: "文字") var text: String
    @Parameter(title: "会话 ID（可留空）") var recipient: String?

    static var parameterSummary: some ParameterSummary {
        Summary("准备文字草稿 \(\.$text)") { \.$recipient }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let _ = try ShortcutDraftInbox.shared.stage(text, recipient: recipient,
                                                    account: NativeWorkspace.configuredProfileAccount(),
                                                    unlocked: UIApplication.shared.isProtectedDataAvailable)
        return .result()
    }
}

@MainActor
private struct ShortcutDeliveryDriver: TextSubmissionDriver {
    let workspace: NativeWorkspace
    let store: DemoStore
    let scope: UUID
    let permitsSource: @MainActor () -> Bool
    var account: String { workspace.account }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        await workspace.submitShortcutDraft(intent, scope: scope, store: store, permitsSource: permitsSource)
    }
}

@MainActor
struct ShortcutDraftPanel<Connection: View>: View {
    let draftID: UUID
    let workspace: NativeWorkspace
    let inbox: ShortcutDraftInbox
    var origin: ShortcutDraftInbox.Origin = .shortcut
    @ViewBuilder let connection: () -> Connection
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var editedText: String?
    @State private var selectedRecipient: String?
    @State private var confirm = false
    @State private var prepared: Confirmation?
    @State private var delivery: DeliveryState?
    @State private var failure = false

    private struct Confirmation {
        let review: ShortcutDraftInbox.Review
        let scope: UUID
        let store: ObjectIdentifier
        let title: String
    }

    private enum DeliveryState: Equatable {
        case submitting, complete(DeliveryPhase)
    }

    private var visibleDraft: ShortcutDraftInbox.Draft? {
        guard scene == .active, let draft = inbox.draft,
              draft.id == draftID, draft.account == workspace.account,
              draft.deadline > .now, draft.permitsSource() else { return nil }
        return draft
    }

    var body: some View {
        NavigationStack {
            Form {
                if scene == .active {
                    if let delivery { outcome(delivery) }
                    else if let draft = visibleDraft {
                        if let store = workspace.inbox, workspace.phase == .connected, store.hasOpenLiveInbox {
                            editor(draft, store: store)
                        } else {
                            Section {
                                NavigationLink("连接此账号", destination: connection)
                            } footer: {
                                Text("草稿仅在本机暂存三分钟。打开草稿不会自动登录或发送。")
                            }
                        }
                    } else {
                        ContentUnavailableView("草稿已失效", systemImage: "clock")
                    }
                } else {
                    ContentUnavailableView("草稿不可查看", systemImage: "lock")
                }
            }
            .navigationTitle(origin == .summary ? String(localized: "摘要发送草稿") : String(localized: "快捷指令草稿"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(delivery == nil ? String(localized: "丢弃") : String(localized: "关闭")) {
                        inbox.cancel(draftID)
                        dismiss()
                    }
                    .disabled(delivery == .submitting)
                }
            }
        }
        .interactiveDismissDisabled(true)
        .confirmationDialog("发送这条文字？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认发送") { submit() }
            Button(String(localized: "取消"), role: .cancel) { prepared = nil }
        } message: {
            if let prepared { Text(String(localized: "shortcuts.draft.recipient", defaultValue: "收件人：\(prepared.title)（\(prepared.review.recipient)）")) }
        }
        .alert("未提交", isPresented: $failure) {
            Button("好", role: .cancel) {}
        } message: {
            Text("草稿或会话已失效，或本机无法保存。没有发出新请求。")
        }
        .onChange(of: scene) { if scene != .active { prepared = nil; confirm = false } }
        .onChange(of: inbox.draft?.id) { _, id in
            if id != draftID {
                editedText = nil
                selectedRecipient = nil
                prepared = nil
                confirm = false
            }
        }
    }

    private func eligible(_ id: String, store: DemoStore) -> Bool {
        ShortcutDraftInbox.validRecipient(id, account: workspace.account) && store.canMessageIdentity(id)
    }

    private func chat(for id: String?, store: DemoStore) -> Chat? {
        guard let id, eligible(id, store: store) else { return nil }
        return store.directoryMatches(id).first { $0.id == id }
    }

    @ViewBuilder private func editor(_ draft: ShortcutDraftInbox.Draft, store: DemoStore) -> some View {
        let recipient = chat(for: draft.requestedRecipient ?? selectedRecipient, store: store)
        let text = editedText ?? draft.text
        Section("收件人") {
            if let recipient {
                LabeledContent {
                    VStack(alignment: .trailing) {
                        Text(verbatim: store.currentTitle(recipient))
                        Text(verbatim: recipient.id).font(.caption).foregroundStyle(.secondary)
                    }
                } label: {
                    Label(recipient.group ? String(localized: "群聊") : String(localized: "会话"), systemImage: recipient.symbol)
                }
            } else if let requested = draft.requestedRecipient {
                Label("本机找不到这个可发送的会话", systemImage: "exclamationmark.circle")
                Text(verbatim: requested).font(.caption).foregroundStyle(.secondary)
            }
            if draft.requestedRecipient == nil {
                NavigationLink(recipient == nil ? String(localized: "选择会话") : String(localized: "更换会话")) {
                    ShortcutDraftRecipientPicker(store: store, workspace: workspace) { selectedRecipient = $0 }
                }
            }
        }
        Section("文字") {
            TextEditor(text: Binding(get: { editedText ?? draft.text }, set: { editedText = String($0.prefix(4097)) }))
                .frame(minHeight: 110)
                .accessibilityLabel("草稿文字")
        }
        Section {
            Button("核对后发送") {
                guard let recipient, let scope = workspace.shortcutDraftScope(store: store),
                      let review = inbox.review(draftID, account: workspace.account, recipient: recipient.id, text: text) else { return }
                prepared = .init(review: review, scope: scope, store: ObjectIdentifier(store), title: store.currentTitle(recipient))
                confirm = true
            }
            .disabled(recipient == nil || ShortcutDraftInbox.normalizedText(text) == nil)
        } footer: {
            Text(origin == .summary ? String(localized: "请核对摘要后再发送。不会替换聊天输入框。") :
                    "这是快捷指令创建的独立草稿，不会替换聊天输入框。")
        }
    }

    private func submit() {
        let frozen = prepared
        prepared = nil
        guard scene == .active, delivery == nil, let frozen, let store = workspace.inbox,
              let source = inbox.draft, source.id == draftID, source.permitsSource(),
              frozen.store == ObjectIdentifier(store), workspace.shortcutDraftScope(store: store) == frozen.scope,
              let key = inbox.queue(frozen.review, account: workspace.account,
                                    permits: { eligible($0, store: store) },
                                    save: { store.enqueueText($0, to: $1) }) else {
            failure = true
            return
        }
        editedText = nil
        delivery = .submitting
        let driver = ShortcutDeliveryDriver(workspace: workspace, store: store, scope: frozen.scope,
                                            permitsSource: source.permitsSource)
        Task {
            let committed = await store.submitText(key, confirmedRecipient: frozen.review.recipient, using: driver)
            let phase = store.snapshot.messages.first { $0.key == key }.flatMap(store.displayPhase)
            if committed || phase == .queued || phase == .cancelled {
                delivery = .complete(phase ?? .needsReview)
            } else {
                delivery = .complete(.needsReview)
            }
        }
    }

    @ViewBuilder private func outcome(_ state: DeliveryState) -> some View {
        switch state {
        case .submitting: ProgressView(String(localized: "正在提交"))
        case .complete(let phase):
            Label(phase.title, systemImage: phase.symbol)
            if phase == .needsReview {
                Text("请先到会话或「本机任务」核对，不要重复发送。").foregroundStyle(.secondary)
            } else if phase == .queued {
                Text("未向微信提交；可在「本机任务」查找这条记录。").foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
private struct ShortcutDraftRecipientPicker: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 30

    var body: some View {
        List {
            if scene == .active, workspace.shortcutDraftScope(store: store) != nil {
                let rows = store.directoryMatches(query).filter {
                    ShortcutDraftInbox.validRecipient($0.id, account: workspace.account) && store.canMessageIdentity($0.id)
                }
                ForEach(rows.prefix(limit)) { chat in
                    Button {
                        guard scene == .active, workspace.shortcutDraftScope(store: store) != nil,
                              store.canMessageIdentity(chat.id) else { return }
                        select(chat.id)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: store.currentTitle(chat))
                            Text(verbatim: chat.id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if rows.count > limit { Button("查看更多") { limit += 30 } }
                if rows.isEmpty { ContentUnavailableView("没有匹配会话", systemImage: "magnifyingglass") }
            }
        }
        .navigationTitle("选择收件人")
        .searchable(text: $query, prompt: "名称或会话 ID")
        .onChange(of: query) { limit = 30 }
    }
}
#endif
