import Foundation

enum LocalMentionKind: String, CaseIterable, Identifiable {
    case direct, everyone
    var id: Self { self }
    var title: String { self == .direct ? "@我" : "@所有人" }

    static func classify(_ row: ChatMessage, account: String) -> Self? {
        guard !row.isLocal, !row.outgoing, TextDelivery.validServerID(row.id),
              row.threadID.hasSuffix("@chatroom") || row.threadID.hasSuffix("@im.chatroom"),
              let ids = row.mentionIDs else { return nil }
        // If wire metadata includes both, classify once as a direct mention.
        if ids.contains(account) { return .direct }
        if ids.contains("notify@all") { return .everyone }
        return nil
    }
}

struct LocalMentionHit: Identifiable {
    fileprivate let account: String
    let id: MessageKey
    let chat: Chat
    let kind: LocalMentionKind
    let date: Date
    let sender: String?
    let preview: String
    let unread: Bool
}

/// Derived once per inbox row revision. Store offsets, not copies of message
/// bodies; visibility, names and unread state are resolved at query time.
final class LocalMentionIndex {
    struct Entry {
        let offset: Int
        let kind: LocalMentionKind
    }

    let entries: [Entry]
    let rooms: Set<String>

    init(rows: [ChatMessage], account: String) {
        var entries: [Entry] = []
        var rooms: Set<String> = []
        for (offset, row) in rows.enumerated() {
            guard let kind = LocalMentionKind.classify(row, account: account) else { continue }
            entries.append(Entry(offset: offset, kind: kind))
            rooms.insert(row.threadID)
        }
        entries.sort { left, right in
            let lhs = rows[left.offset], rhs = rows[right.offset]
            return (lhs.timestamp, lhs.threadID, lhs.id) > (rhs.timestamp, rhs.threadID, rhs.id)
        }
        self.entries = entries
        self.rooms = rooms
    }

    static func sharesRows(_ previous: [ChatMessage], _ next: [ChatMessage]) -> Bool {
        guard previous.count == next.count else { return false }
        guard !previous.isEmpty else { return true }
        // Both arrays are alive in these closures; any row mutation while
        // the old snapshot is retained requires a separate COW buffer.
        return previous.withUnsafeBufferPointer { lhs in
            next.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress }
        }
    }
}

/// Backfill uses only authenticated sync packets the inbox already retained
/// with the original message. The Rust projection still validates the source.
enum LocalMentionBackfill {
    struct Source: Equatable, Sendable {
        let key: MessageKey
        let timestamp: TimeInterval
        let packet: Data

        init?(_ row: ChatMessage) {
            guard !row.isLocal, !row.outgoing, !row.isSystemNotice, row.callHistory == nil,
                  TextDelivery.validServerID(row.id),
                  row.threadID.hasSuffix("@chatroom") || row.threadID.hasSuffix("@im.chatroom"),
                  let packet = Self.packet(of: row), (1...(192 * 1024)).contains(packet.count)
            else { return nil }
            self.key = row.key
            self.timestamp = row.timestamp
            self.packet = packet
        }

        private static func packet(of row: ChatMessage) -> Data? {
            [row.attachedImage?.protectedPacket, row.attachedFile?.protectedPacket,
             row.attachedVideo?.protectedPacket, row.attachedVoice?.protectedPacket,
             row.attachedSticker?.protectedPacket, row.attachedForward?.protectedPacket,
             row.attachedLink?.channelsPacket, row.attachedLink?.channelsCoverPacket]
                .compactMap { $0 }.first
        }
    }

    struct Review: Sendable {
        let account: String
        let sources: [Source]
    }

    enum Result: Equatable {
        case applied(Int), unchanged, changed, invalidSource, storageUnavailable

        var message: String {
            switch self {
            case .applied(let count): "已补录 \(count) 条本机提及。"
            case .unchanged: "没有找到可补录的提及。"
            case .changed: "当前账号或会话权限已变化，未写入。"
            case .invalidSource: "无法核对保留的原始记录，未写入。"
            case .storageUnavailable: "无法保存补录结果，原记录未改变。"
            }
        }
    }

    static func recover(_ review: Review) throws -> [MessageKey: [String]] {
        var found: [MessageKey: [String]] = [:]
        var batch: [Source] = []
        var bytes = 0

        func decode() throws {
            guard !batch.isEmpty else { return }
            try Task.checkCancellation()
            let commands = batch.map { DeferredCommand(kind: 5, payload: Array($0.packet)) }
            let page = try RustSync.reproject(commands, account: review.account)
            let byKey = Dictionary(grouping: page.messages, by: \.key)
            for source in batch {
                guard let candidates = byKey[source.key], candidates.count == 1, let row = candidates.first,
                      Source(row) == source, let ids = row.mentionIDs,
                      LocalMentionKind.classify(row, account: review.account) != nil,
                      ids.count <= 128, Set(ids).count == ids.count,
                      ids.allSatisfy({ $0 == "notify@all" || MentionScope.validID($0) })
                else { continue }
                found[source.key] = ids
            }
            batch.removeAll(keepingCapacity: true)
            bytes = 0
        }

        for source in review.sources {
            if batch.count == 24 || bytes + source.packet.count > 192 * 1024 { try decode() }
            batch.append(source)
            bytes += source.packet.count
        }
        try decode()
        return found
    }
}

/// Derives from the owning iPhone inbox, without a second message store
/// or inference from hand-typed @ signs.
extension DemoStore {
    struct LocalMentionPage {
        let count: Int
        let items: [LocalMentionHit]
    }

    func localMentionHistory(query: String = "", kind: LocalMentionKind? = nil, limit: Int = 30,
                             scopedTo scope: Set<String>? = nil, includeLocalNames: Bool = false) -> LocalMentionPage {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (term.isEmpty || InboxSearchScope.term(term) != nil), limit > 0,
              let index = localMentionCandidates() else {
            return .init(count: 0, items: [])
        }
        let groups = localMentionThreads(in: index.rooms, scopedTo: scope)
        guard !groups.isEmpty else { return .init(count: 0, items: []) }
        let rows = snapshot.messages
        let account = snapshot.account
        let peerQuery = PeerSearchQuery(term)
        let matchingRooms = peerQuery.isEmpty ? [] : Set(groups.values.lazy.filter {
            self.matchesArchiveThread($0, query: peerQuery)
        }.map(\.id))
        let unread = snapshot.unreadMessageKeys ?? []
        var count = 0
        var items: [LocalMentionHit] = []
        for entry in index.entries where kind == nil || entry.kind == kind {
            let row = rows[entry.offset]
            guard let group = groups[row.threadID], isLocalReadRecord(row) else { continue }
            if !peerQuery.isEmpty && !matchingRooms.contains(row.threadID) &&
                !displayBody(row).localizedStandardContains(term) {
                guard let sender = verifiedSender(row) else { continue }
                let senderMatches = includeLocalNames && scope == nil
                    ? memberMatches(sender, query: peerQuery)
                    : sender.displayName.localizedStandardContains(term)
                guard senderMatches else { continue }
            }
            count += 1
            guard items.count < limit else { continue }
            let preview = displayBody(row).prefix(200).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            items.append(LocalMentionHit(account: account, id: row.key, chat: group, kind: entry.kind, date: row.date,
                                         sender: verifiedSender(row)?.displayName, preview: preview,
                                         unread: unread.contains(row.key)))
        }
        return .init(count: count, items: items)
    }

    func permitsLocalMention(_ hit: LocalMentionHit) -> Bool {
        guard hit.account == snapshot.account,
              let row = localReadMessage(hit.id, thread: hit.chat.id) else { return false }
        return LocalMentionKind.classify(row, account: snapshot.account) == hit.kind
    }
}

#if os(iOS)
import SwiftUI

@MainActor
struct LocalMentionHistory<Destination: View>: View {
    let store: DemoStore
    let workspace: NativeWorkspace?
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination
    @Environment(\.scenePhase) private var scene
    @State private var kind: LocalMentionKind?
    @State private var query = ""
    @State private var limit = 30
    @State private var backfillReview: LocalMentionBackfill.Review?
    @State private var backfillLease: UUID?
    @State private var confirmingBackfill = false
    @State private var backfillTask: Task<Void, Never>?
    @State private var backfillMessage: String?

    private var lease: UUID? { workspace?.connectedInboxLease(store: store) }
    private var permitted: Bool {
        scene == .active && (workspace.map {
            $0.phase == .connected && $0.inbox === store && store.hasOpenLiveInbox
        } ?? true)
    }

    var body: some View {
        Group {
            if permitted {
                List {
                    Section {
                        Picker("提及类型", selection: $kind) {
                            Text("全部").tag(nil as LocalMentionKind?)
                            ForEach(LocalMentionKind.allCases) { type in
                                Text(type.title).tag(Optional(type))
                            }
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        Text("只显示本机同步到的真实提及；不根据消息里手打的 @ 推断。")
                    }
                    results
                    if lease != nil {
                        Section {
                            Button(action: reviewBackfill) {
                                Label("补录本机提及", systemImage: "arrow.clockwise")
                            }
                            .disabled(backfillTask != nil)
                            if backfillTask != nil { ProgressView("正在核对本机记录…") }
                            if let backfillMessage { Text(backfillMessage).foregroundStyle(.secondary) }
                        } footer: {
                            Text("只核对已保存在这台 iPhone 上的原始记录，不下载旧消息、不标记已读。")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: "搜索群名、发件人或内容")
            } else {
                ContentUnavailableView("群聊提及不可查看", systemImage: "lock",
                                       description: Text("请返回当前账号并重新打开。"))
            }
        }
        .navigationTitle("群聊提及")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: kind) { limit = 30 }
        .onChange(of: query) { limit = 30 }
        .onChange(of: lease) { stopBackfill() }
        .onChange(of: scene) { if scene == .background { stopBackfill() } }
        .onDisappear { stopBackfill() }
        .alert("补录本机提及？", isPresented: $confirmingBackfill) {
            Button("开始补录", action: startBackfill)
            Button("取消", role: .cancel, action: stopBackfill)
        } message: {
            Text("核对当前账号本机保留的 \(backfillReview?.sources.count ?? 0) 条原始记录。只补充可证实的群聊提及。")
        }
    }

    private func reviewBackfill() {
        guard permitted, let lease else { return }
        backfillMessage = nil
        guard let review = store.reviewLocalMentionBackfill() else {
            backfillMessage = "没有可核对的本机原始记录。"
            return
        }
        backfillReview = review
        backfillLease = lease
        confirmingBackfill = true
    }

    private func startBackfill() {
        guard permitted, let backfillReview, let backfillLease, lease == backfillLease, backfillTask == nil else { return }
        self.backfillReview = nil
        self.backfillLease = nil
        backfillTask = Task {
            let result = await store.backfillLocalMentions(backfillReview) {
                permitted && lease == backfillLease
            }
            guard !Task.isCancelled else { return }
            backfillTask = nil
            if permitted, lease == backfillLease { backfillMessage = result.message }
        }
    }

    private func stopBackfill() {
        backfillTask?.cancel()
        backfillTask = nil
        backfillReview = nil
        backfillLease = nil
        confirmingBackfill = false
        backfillMessage = nil
    }

    @ViewBuilder private var results: some View {
        let page = store.localMentionHistory(query: query, kind: kind, limit: limit, includeLocalNames: true)
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Section("本机提及 · \(page.count)") {
            if !term.isEmpty && InboxSearchScope.term(term) == nil {
                Text("搜索词太长，请缩短后再试。").foregroundStyle(.secondary)
            } else if page.items.isEmpty {
                ContentUnavailableView(term.isEmpty ? "暂无群聊提及" : "没有匹配的提及", systemImage: "at.circle")
            } else {
                ForEach(page.items) { hit in
                    NavigationLink {
                        if permitted, store.permitsLocalMention(hit) {
                            destination(hit.chat, hit.id)
                        } else {
                            ContentUnavailableView("原消息已不可查看", systemImage: "bubble.left")
                        }
                    } label: {
                        item(hit)
                    }
                    .accessibilityHint("定位原消息，不改变已读状态")
                }
                if page.count > limit { Button("显示更早的提及") { limit += 30 } }
            }
        }
    }

    private func item(_ hit: LocalMentionHit) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if hit.unread {
                    Circle().fill(Color.teal).frame(width: 6, height: 6)
                        .accessibilityLabel("未读")
                }
                Text(verbatim: store.currentTitle(hit.chat)).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 5)
                Text(hit.kind.title).font(.caption.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .foregroundStyle(hit.kind == .direct ? Color.teal : Color.secondary)
                    .background(.secondary.opacity(0.10), in: Capsule())
            }
            if let sender = hit.sender { Text(verbatim: sender).font(.caption).foregroundStyle(.secondary) }
            if !hit.preview.isEmpty { Text(verbatim: hit.preview).font(.subheadline).lineLimit(2) }
            Text(hit.date, format: .dateTime.month().day().hour().minute())
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
#endif
