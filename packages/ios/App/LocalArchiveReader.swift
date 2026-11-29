import CryptoKit
import Foundation

/// A separate, foreground-only capability. The ordinary conversation tool
/// has no account-wide selector and cannot mint an archive capability.
@MainActor
final class LocalArchiveReader {
    enum Issue: Error, Equatable { case scope, invalidQuery, invalidCursor, unknownThread, unavailableMessage }

    struct Thread: Codable, Identifiable {
        let id: String
        let title: String
        let kind: String
        let unreadCount: Int
    }

    struct MediaLookup: Codable, Identifiable {
        static let limit = 40
        let messageId: String
        let media: LocalMediaStatus?
        let error: String?
        var id: String { messageId }
    }

    struct Message: Codable, Identifiable {
        let thread: Thread
        let record: LocalConversationReader.Record
        let previewKind: PreviewKind?
        let quote: Quote?
        var link: WebCard? = nil
        var id: String { record.id }
    }

    struct Quote: Codable {
        let state: String
        let kind: EmbeddedQuoteExcerpt.Kind?
        let text: String?
        let textTruncated: Bool
        let originalMessageId: String?
        var embeddedVariants: [LocalMediaStatus.Variant]? = nil
        var link: WebCard? = nil
    }

    struct WebCard: Codable {
        let kind: LinkCard.Kind
        let title: String?
        let summary: String?
        let source: String?
        let url: String
    }

    struct CachedGroupMember: Codable, Identifiable {
        let id: String
        let displayName: String
        let nickname: String?
        let role: MemberRole?
        let isSelf: Bool
    }

    struct CachedGroup: Codable {
        let group: Thread
        let rosterState: String
        let cachedMemberCount: Int
        let members: Page<CachedGroupMember>
        var source = "cached"
        var membershipAbsence = "unconfirmed"
    }

    struct FriendRequestView: Codable, Identifiable {
        let id: String
        let peer: String
        let date: Date
        let direction: FriendRequestDirection
        let greeting: String
        let greetingTruncated: Bool
        let actionable: Bool
        let outcome: FriendRequestOutcome?
    }

    struct ContactView: Codable, Identifiable {
        let id: String
        let username: String
        let nickname: String?
        let alias: String?
    }

    enum MediaFilter: String, Codable, CaseIterable, Identifiable {
        case all, image, video, file, link, voice, sticker

        var id: Self { self }

        var title: String {
            switch self {
            case .all: "全部"
            case .image: "图片"
            case .video: "视频"
            case .file: "文件"
            case .link: "链接"
            case .voice: "语音"
            case .sticker: "表情"
            }
        }

        var symbol: String {
            switch self {
            case .all: "square.grid.2x2"
            case .image: "photo"
            case .video: "play.rectangle"
            case .file: "doc"
            case .link: "link"
            case .voice: "waveform"
            case .sticker: "face.smiling"
            }
        }

        static func classify(_ row: ChatMessage) -> Self? {
            if row.attachedImage != nil { return .image }
            if row.attachedVideo != nil || row.attachedLink?.kind == .channels { return .video }
            if row.attachedFile != nil { return .file }
            if row.attachedLink != nil { return .link }
            if row.attachedVoice != nil { return .voice }
            if row.attachedSticker != nil { return .sticker }
            return nil
        }

        func title(for row: ChatMessage) -> String {
            row.attachedFile?.name ?? row.attachedLink?.headline ?? title
        }
    }

    struct MediaItem: Codable, Identifiable {
        let id: String
        let filter: MediaFilter
        let title: String
        let date: Date
        let previewKind: PreviewKind?
    }

    enum PreviewKind: String, Codable {
        case image, file, video, voice, sticker, channels

        static func incoming(_ row: ChatMessage) -> (Self, Data)? {
            if let image = row.attachedImage, image.isValid, let packet = image.protectedPacket { return (.image, packet) }
            if let file = row.attachedFile, file.isValid, let packet = file.protectedPacket { return (.file, packet) }
            if let video = row.attachedVideo, video.isValid, let packet = video.protectedPacket { return (.video, packet) }
            if let voice = row.attachedVoice, voice.isValid, let packet = voice.protectedPacket { return (.voice, packet) }
            if let sticker = row.attachedSticker, sticker.isValid, let packet = sticker.protectedPacket { return (.sticker, packet) }
            if let card = row.attachedLink, card.kind == .channels, card.isValid, let packet = card.channelsPacket { return (.channels, packet) }
            return nil
        }
    }

    /// Not serializable and not exposed as an agent operation. Only an
    /// explicit UI action creates a sheet for an exact authorized source.
    struct Preview: Identifiable {
        let id = UUID()
        let kind: PreviewKind
        let key: MessageKey
        fileprivate let token: String
        fileprivate let grant: UUID
        fileprivate let fingerprint: SHA256.Digest
    }

    struct Page<T: Codable>: Codable {
        let items: [T]
        let nextCursor: String?
        let sourceGeneration: UUID
        var coverage = "local_only"
    }

    private enum Request: Equatable {
        case threads(String)
        case messages(term: String?, thread: String?)
        case conversationMedia(thread: String, filter: MediaFilter, term: String)
        case groupRoster(thread: String, search: String)
        case friendRequests(direction: FriendRequestDirection, actionableOnly: Bool, search: String)
        case contacts(String)
    }

    private enum Key {
        case thread(String)
        case message(MessageKey)
        case member(String)
        case friendRequest(String)
        case contact(String)
    }

    private struct Slice {
        let request: Request
        let keys: [Key]
        let expiry: ContinuousClock.Instant
    }

    private struct Cursor {
        let slice: UUID
        let offset: Int
    }

    private let store: DemoStore
    private let allowedThreads: Set<String>
    private let permitsRead: () -> Bool
    private let allowWebLinks: Bool
    private let observeMedia: (ChatMessage) -> LocalMediaStatus.Observation
    private let generation = UUID()
    private let rosterTokenKey = SymmetricKey(size: .bits256)
    private var revoked = false
    private var threadTokens: [String: UUID] = [:]
    private var threadKeys: [UUID: String] = [:]
    private var messageTokens: [MessageKey: UUID] = [:]
    private var messageKeys: [UUID: MessageKey] = [:]
    private var memberKeys: [String: (room: String, member: String)] = [:]
    private var friendRequestIDs: [String: UUID] = [:]
    private var friendRequestKeys: [UUID: String] = [:]
    private var contactIDs: [String: UUID] = [:]
    private var contactKeys: [UUID: String] = [:]
    private var slices: [UUID: Slice] = [:]
    private var sliceOrder: [UUID] = []
    private var cursors: [UUID: Cursor] = [:]
    private var cursorOrder: [UUID] = []

    init?(store: DemoStore, threads: Set<String>,
          allowWebLinks: Bool = false,
          allowEmpty: Bool = false,
          observeMedia: @escaping (ChatMessage) -> LocalMediaStatus.Observation = { _ in .init() },
          permitsRead: @escaping () -> Bool) {
        let allowed = Set(store.localArchiveThreads().map(\.id))
        guard (allowEmpty || !threads.isEmpty), threads.isSubset(of: allowed), permitsRead() else { return nil }
        self.store = store
        self.allowedThreads = threads
        self.permitsRead = permitsRead
        self.allowWebLinks = allowWebLinks
        self.observeMedia = observeMedia
    }

    var isAuthorized: Bool { !revoked && permitsRead() }
    var threadCount: Int { isAuthorized ? allowedThreads.count : 0 }
    var scopeRevision: Set<String> { isAuthorized ? Set(currentThreads().keys) : [] }
    var recalls: Set<MessageKey> {
        guard isAuthorized else { return [] }
        return Set((store.snapshot.recalled ?? []).filter { allowedThreads.contains($0.threadID) })
    }

    func revoke() {
        revoked = true
        slices.removeAll(); sliceOrder.removeAll()
        cursors.removeAll(); cursorOrder.removeAll()
        threadTokens.removeAll(); threadKeys.removeAll()
        messageTokens.removeAll(); messageKeys.removeAll()
        memberKeys.removeAll()
        friendRequestIDs.removeAll(); friendRequestKeys.removeAll()
        contactIDs.removeAll(); contactKeys.removeAll()
    }

    func threads(query: String = "", limit: Int = 20, cursor: String? = nil) throws -> Page<Thread> {
        try check(limit)
        let term = try queryTerm(query, required: false)
        let chats = currentThreads()
        return try page(.threads(term), limit: limit, cursor: cursor) {
            let peerQuery = PeerSearchQuery(term)
            return chats.values.filter { store.matchesArchiveThread($0, query: peerQuery) }.sorted {
                let order = store.currentTitle($0).localizedStandardCompare(store.currentTitle($1))
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }.map { .thread($0.id) }
        } project: { key in
            guard case .thread(let id) = key, let chat = chats[id] else { return nil }
            return self.threadView(chat)
        }
    }

    func history(threadId: String, limit: Int = 20, cursor: String? = nil) throws -> Page<Message> {
        try check(limit)
        return try messages(term: nil, thread: resolveThread(threadId), limit: limit, cursor: cursor)
    }

    func search(_ query: String, threadId: String? = nil, limit: Int = 20, cursor: String? = nil) throws -> Page<Message> {
        try check(limit)
        return try messages(term: queryTerm(query, required: true), thread: threadId.map(resolveThread),
                            limit: limit, cursor: cursor)
    }

    func readMessages(query: String?, threadId: String? = nil, limit: Int = 20, cursor: String? = nil) async throws -> Page<Message> {
        try check(limit)
        let term = try query.map { try queryTerm($0, required: true) }
        let thread = try threadId.map(resolveThread)
        guard term != nil || thread != nil else { throw Issue.invalidQuery }
        let request = Request.messages(term: term, thread: thread)
        // Reject a foreign, expired or mismatched cursor before walking any rows.
        if let cursor { _ = try savedPosition(cursor, for: request, at: .now) }

        let scope = allowedThreads
        let needsSlice = cursor == nil
        for _ in 0..<2 {
            let revision = store.inboxSearchRevision
            let selected = await store.readInboxInBackground(revision: revision, permitted: { self.isAuthorized }) { reader in
                Self.selectMessages(in: reader, scope: scope, thread: thread, term: term, needsSlice: needsSlice)
            }
            try Task.checkCancellation()
            guard isAuthorized else { throw Issue.scope }
            guard let selected, store.inboxSearchRevision == revision else { continue }
            if let threadId { _ = try resolveThread(threadId) }
            // The offsets belong only to this committed revision. Store
            // cursor keys, never the rows or their copies in the worker.
            let rows = store.snapshot.messages
            return try page(request, limit: limit, cursor: cursor) {
                selected.order.map(Key.message)
            } project: { key in
                guard case .message(let id) = key, let chat = selected.chats[id.threadID],
                      let offset = selected.offsets[id], rows.indices.contains(offset),
                      rows[offset].key == id, self.store.isLocalReadRecord(rows[offset]) else { return nil }
                return self.messageView(rows[offset], chat: chat)
            }
        }
        throw Issue.scope
    }

    private struct MessageSelection: Sendable {
        let chats: [String: Chat]
        let offsets: [MessageKey: Int]
        let order: [MessageKey]
    }

    nonisolated private static func selectMessages(in reader: DemoStore, scope: Set<String>, thread: String?,
                                                   term: String?, needsSlice: Bool) -> MessageSelection {
        let chats = Dictionary(uniqueKeysWithValues: reader.localArchiveThreads().lazy.filter {
            scope.contains($0.id) && (thread == nil || $0.id == thread)
        }.map { ($0.id, $0) })
        let rows = reader.snapshot.messages
        var offsets: [MessageKey: Int] = [:]
        var matched: [Int] = []
        for (offset, row) in rows.enumerated() {
            if Task.isCancelled { break }
            guard chats[row.threadID] != nil, reader.isLocalReadRecord(row) else { continue }
            offsets[row.key] = offset
            if needsSlice && (term.map { LocalConversationReader.searchableBody(row, in: reader).localizedStandardContains($0) } ?? true) {
                matched.append(offset)
            }
        }
        if Task.isCancelled { return .init(chats: [:], offsets: [:], order: []) }
        matched.sort {
            let left = rows[$0], right = rows[$1]
            return (left.timestamp, left.threadID, left.id) > (right.timestamp, right.threadID, right.id)
        }
        return .init(chats: chats, offsets: offsets, order: matched.map { rows[$0].key })
    }

    func contacts(query: String = "", limit: Int = 20, cursor: String? = nil) throws -> Page<ContactView> {
        try check(limit)
        guard store.hasOpenLiveInbox else { throw Issue.scope }
        let term = try queryTerm(query, required: false)
        let search = PeerSearchQuery(term)
        let directory = store.snapshot.directory
        func matches(_ peer: String) -> Bool {
            let row = directory?.contacts[peer]
            return store.isCachedOrdinaryContact(peer) && search.matches([peer, row?.nickname, row?.alias].compactMap { $0 })
        }
        return try page(.contacts(term), limit: limit, cursor: cursor) {
            (directory?.identities ?? []).filter(matches).sorted {
                let first = directory?.contacts[$0]?.nickname ?? $0
                let second = directory?.contacts[$1]?.nickname ?? $1
                let order = first.localizedStandardCompare(second)
                return order == .orderedSame ? $0 < $1 : order == .orderedAscending
            }.map { .contact($0) }
        } project: { key in
            guard case .contact(let peer) = key, matches(peer) else { return nil }
            return self.contactView(peer)
        }
    }

    func authorizedContact(_ id: String) throws -> String {
        guard isAuthorized, let token = UUID(uuidString: id), let peer = contactKeys[token],
              store.isCachedOrdinaryContact(peer) else { throw Issue.scope }
        return peer
    }

    func contact(_ id: String) throws -> ContactView { contactView(try authorizedContact(id)) }

    private func contactView(_ peer: String) -> ContactView {
        if contactKeys.count >= 10_000, contactIDs[peer] == nil {
            contactIDs.removeAll(keepingCapacity: true); contactKeys.removeAll(keepingCapacity: true)
        }
        let token = contactIDs[peer] ?? UUID()
        contactIDs[peer] = token
        contactKeys[token] = peer
        let row = store.snapshot.directory?.contacts[peer]
        return .init(id: token.uuidString, username: peer, nickname: row?.nickname, alias: row?.alias)
    }

    func friendRequests(direction: FriendRequestDirection, actionableOnly: Bool, search: String = "",
                        limit: Int = 20, cursor: String? = nil) throws -> Page<FriendRequestView> {
        try check(limit)
        guard store.hasOpenLiveInbox else { throw Issue.scope }
        let term = try queryTerm(search, required: false)
        let query = PeerSearchQuery(term)
        let rows = store.snapshot.friendRequests ?? []
        let indexed = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        func matches(_ row: IncomingFriendEvent) -> Bool {
            direction.includes(row) && query.matches([row.peer, row.greeting]) &&
                (!actionableOnly || actionableFriend(row))
        }
        return try page(.friendRequests(direction: direction, actionableOnly: actionableOnly, search: term),
                        limit: limit, cursor: cursor) {
            rows.filter(matches).map { .friendRequest($0.id) }
        } project: { key in
            guard case .friendRequest(let id) = key, let row = indexed[id], matches(row) else { return nil }
            return self.friendView(row)
        }
    }

    func friendRequest(_ id: String) throws -> FriendRequestView {
        friendView(try authorizedFriendRequest(id), fullGreeting: true)
    }

    func authorizedFriendRequest(_ id: String) throws -> IncomingFriendEvent {
        guard isAuthorized, store.hasOpenLiveInbox,
              let token = UUID(uuidString: id), let key = friendRequestKeys[token],
              let row = store.snapshot.friendRequests?.first(where: { $0.id == key }) else { throw Issue.scope }
        return row
    }

    private func friendView(_ row: IncomingFriendEvent, fullGreeting: Bool = false) -> FriendRequestView {
        if friendRequestKeys.count >= 1_024, friendRequestIDs[row.id] == nil {
            friendRequestIDs.removeAll(keepingCapacity: true)
            friendRequestKeys.removeAll(keepingCapacity: true)
        }
        let token = friendRequestIDs[row.id] ?? UUID()
        friendRequestIDs[row.id] = token
        friendRequestKeys[token] = row.id
        let receipt = store.friendAcceptance(for: row.peer)
        let maximum = fullGreeting ? 4_096 : 768
        let prefix = row.greeting.utf8.prefix(maximum)
        let greeting = (0...min(3, prefix.count)).lazy.compactMap {
            String(bytes: prefix.dropLast($0), encoding: .utf8)
        }.first ?? ""
        return .init(id: token.uuidString, peer: row.peer, date: row.date, direction: row.incoming ? .incoming : .outgoing,
                     greeting: greeting, greetingTruncated: row.greeting.utf8.count > maximum, actionable: actionableFriend(row),
                     outcome: receipt?.matches(row) == true ? receipt?.outcome : nil)
    }

    private func actionableFriend(_ row: IncomingFriendEvent) -> Bool {
        store.friendAcceptance(for: row.peer)?.matches(row) != true && store.canAcceptFriend(row)
    }

    /// Uses the current grant's opaque thread and member selectors. Only
    /// server-projected roster fields are returned, never private contacts.
    func cachedGroup(threadId: String, search: String = "", limit: Int = 20, cursor: String? = nil,
                     memberId: String? = nil) throws -> CachedGroup {
        try check(limit)
        let room = try resolveThread(threadId)
        guard GroupCreationDraft.validRoom(room), let chat = store.knownGroupChat(room) else { throw Issue.unknownThread }
        let own = store.snapshot.account
        let thread = threadView(chat)
        let group = Thread(id: thread.id, title: thread.title == room ? "群聊" : thread.title,
                           kind: thread.kind, unreadCount: thread.unreadCount)
        let term = try queryTerm(search, required: false)
        guard memberId == nil || (term.isEmpty && cursor == nil) else { throw Issue.invalidQuery }
        guard let roster = store.roster(for: room), roster.room == room, roster.members.contains(where: { $0.id == own }) else {
            guard cursor == nil, memberId == nil else { throw Issue.invalidCursor }
            return .init(group: group, rosterState: "unavailable", cachedMemberCount: 0,
                         members: .init(items: [], nextCursor: nil, sourceGeneration: generation))
        }
        func name(_ label: String?, for member: GroupMember) -> String? {
            guard let label, label.caseInsensitiveCompare(member.id) != .orderedSame else { return nil }
            return label
        }
        func project(_ member: GroupMember) -> CachedGroupMember {
            let token = groupMemberToken(member.id, room: room)
            if memberKeys.count >= 8_192, memberKeys[token] == nil { memberKeys.removeAll(keepingCapacity: true) }
            memberKeys[token] = (room, member.id)
            return .init(id: token, displayName: name(member.displayName, for: member) ?? "群成员",
                         nickname: name(member.nickname, for: member), role: member.role, isSelf: member.id == own)
        }
        let members: Page<CachedGroupMember>
        if let memberId {
            guard let key = memberKeys[memberId], key.room == room,
                  let member = roster.members.first(where: { $0.id == key.member })
            else { throw Issue.invalidQuery }
            members = .init(items: [project(member)], nextCursor: nil, sourceGeneration: generation)
        } else {
            let query = PeerSearchQuery(term)
            let cached = Dictionary(uniqueKeysWithValues: roster.members.map { ($0.id, $0) })
            func matches(_ row: GroupMember) -> Bool {
                query.matches([name(row.displayName, for: row), name(row.nickname, for: row)].compactMap { $0 })
            }
            members = try page(.groupRoster(thread: room, search: term), limit: limit, cursor: cursor) {
                roster.members.filter(matches).sorted {
                    let order = $0.displayName.localizedStandardCompare($1.displayName)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }.map { .member($0.id) }
            } project: { key in
                guard case .member(let id) = key, let row = cached[id], matches(row) else { return nil }
                return project(row)
            }
        }
        return .init(group: group, rosterState: roster.complete ? "cached_complete" : "cached_partial",
                     cachedMemberCount: roster.members.count, members: members)
    }

    private func groupMemberToken(_ member: String, room: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data((room + "\u{0}" + member).utf8), using: rosterTokenKey)
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // UI-only browse of one fixed conversation. Listing never invokes
    // observeMedia, which can inspect metadata for a verified cached copy.
    func conversationMedia(in thread: String, filter: MediaFilter, query: String = "",
                           limit: Int = 24, cursor: String? = nil) throws -> Page<MediaItem> {
        try check(limit)
        guard allowedThreads == [thread], store.canReadLocalThread(thread) else { throw Issue.unknownThread }
        let term = try queryTerm(query, required: false)
        let rows = store.localArchiveRows(in: allowedThreads)
        let indexed = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        return try page(.conversationMedia(thread: thread, filter: filter, term: term), limit: limit, cursor: cursor) {
            rows.lazy.filter { row in
                guard let kind = MediaFilter.classify(row), filter == .all || kind == filter else { return false }
                return term.isEmpty || kind.title(for: row).localizedStandardContains(term) ||
                    row.attachedLink?.destinationLabel?.localizedStandardContains(term) == true
            }.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }.map { .message($0.key) }
        } project: { key in
            guard case .message(let id) = key, let row = indexed[id],
                  let kind = MediaFilter.classify(row) else { return nil }
            return .init(id: self.messageToken(row.key), filter: kind, title: kind.title(for: row),
                         date: row.date, previewKind: PreviewKind.incoming(row)?.0)
        }
    }

    func message(_ id: String) throws -> Message {
        let key = try resolveMessage(id)
        guard let chat = currentThreads()[key.threadID], let row = store.localReadMessage(key, thread: chat.id)
        else { throw Issue.unavailableMessage }
        return messageView(row, chat: chat, detailed: true)
    }

    func media(_ id: String) throws -> LocalMediaStatus {
        let key = try resolveMessage(id)
        if store.isRecalled(key) { return .init(messageId: id, state: .recalled, copies: []) }
        guard let row = store.localReadMessage(key, thread: key.threadID) else { throw Issue.unavailableMessage }
        return .project(row, id: id, observation: observeMedia(row))
    }

    /// Metadata only. Preserve input order and isolate an unavailable token
    /// without distinguishing it from one owned by another reader/grant.
    func mediaBatch(_ ids: [String]) throws -> [MediaLookup] {
        guard isAuthorized else { throw Issue.scope }
        guard (1...MediaLookup.limit).contains(ids.count) else { throw Issue.invalidQuery }
        var seen = Set<UUID>()
        for id in ids {
            guard id.utf8.count == 36, let token = UUID(uuidString: id), seen.insert(token).inserted
            else { throw Issue.invalidQuery }
        }
        let scope = scopeRevision
        let retainedRecalls = recalls
        var results: [MediaLookup] = []
        results.reserveCapacity(ids.count)
        for id in ids {
            do { results.append(.init(messageId: id, media: try media(id), error: nil)) }
            catch Issue.unavailableMessage {
                results.append(.init(messageId: id, media: nil, error: "unavailable"))
            }
        }
        guard isAuthorized, scopeRevision == scope, recalls == retainedRecalls else { throw Issue.scope }
        return results
    }

    func quote(_ id: String) throws -> Quote? {
        let key = try resolveMessage(id)
        if store.isRecalled(key) {
            return .init(state: "recalled", kind: nil, text: nil, textTruncated: false, originalMessageId: nil)
        }
        guard let row = store.localReadMessage(key, thread: key.threadID) else { throw Issue.unavailableMessage }
        return quoteView(row, detailed: true)
    }

    func original(_ id: String) -> (Chat, MessageKey)? {
        guard let key = try? resolveMessage(id), let chat = currentThreads()[key.threadID],
              store.localReadMessage(key, thread: chat.id) != nil else { return nil }
        return (chat, key)
    }

    func preparePreview(_ id: String) -> Preview? {
        guard let key = try? resolveMessage(id), let row = store.localReadMessage(key, thread: key.threadID),
              let (kind, packet) = PreviewKind.incoming(row) else { return nil }
        return .init(kind: kind, key: key, token: id, grant: generation, fingerprint: SHA256.hash(data: packet))
    }

    func permitsPreview(_ preview: Preview) -> Bool {
        guard preview.grant == generation, let key = try? resolveMessage(preview.token), key == preview.key,
              let row = store.localReadMessage(key, thread: key.threadID),
              let (kind, packet) = PreviewKind.incoming(row), kind == preview.kind else { return false }
        return SHA256.hash(data: packet) == preview.fingerprint
    }

    func visibleOrigins(_ ids: [String]) -> [String: (Chat, MessageKey)] {
        guard isAuthorized, !ids.isEmpty else { return [:] }
        let chats = currentThreads()
        let visible = Set(store.localArchiveRows(in: Set(chats.keys)).map(\.key))
        var origins: [String: (Chat, MessageKey)] = [:]
        for id in ids {
            guard let token = UUID(uuidString: id), let key = messageKeys[token],
                  visible.contains(key), let chat = chats[key.threadID] else { continue }
            origins[id] = (chat, key)
        }
        return origins
    }

    private func check(_ limit: Int) throws {
        guard isAuthorized else { throw Issue.scope }
        guard (1...50).contains(limit) else { throw Issue.invalidQuery }
    }

    private func queryTerm(_ value: String, required: Bool) throws -> String {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.utf8.count <= 256, !required || !normalized.isEmpty else { throw Issue.invalidQuery }
        return normalized
    }

    private func currentThreads() -> [String: Chat] {
        Dictionary(uniqueKeysWithValues: store.localArchiveThreads().lazy.filter {
            self.allowedThreads.contains($0.id)
        }.map { ($0.id, $0) })
    }

    private func resolveThread(_ id: String) throws -> String {
        guard id.utf8.count == 36, let token = UUID(uuidString: id), let key = threadKeys[token],
              allowedThreads.contains(key), store.canReadLocalThread(key) else { throw Issue.unknownThread }
        return key
    }

    func authorizedThreadID(for token: String) -> String? {
        guard isAuthorized else { return nil }
        return try? resolveThread(token)
    }

    func authorizedVoiceMembers(_ ids: [String], in room: String) throws -> [String] {
        guard isAuthorized, allowedThreads.contains(room), store.canReadLocalThread(room),
              (1...GroupVoiceSelection.limit).contains(ids.count), Set(ids).count == ids.count
        else { throw Issue.scope }
        let members = try ids.map { id -> String in
            guard id.utf8.count == 32, let row = memberKeys[id], row.room == room else { throw Issue.scope }
            return row.member
        }
        let candidates = GroupVoiceSelection.candidates(in: store.roster(for: room), group: room, account: store.snapshot.account)
        guard let checked = GroupVoiceSelection.selected(Set(members), from: candidates) else { throw Issue.scope }
        return checked.map(\.id)
    }

    func authorizedGroupMembers(_ ids: [String], in room: String) throws -> [String] {
        guard isAuthorized, allowedThreads.contains(room), store.canReadLocalThread(room),
              GroupCreationDraft.validRoom(room), (1...128).contains(ids.count), Set(ids).count == ids.count
        else { throw Issue.scope }
        return try ids.map { token in
            guard token.utf8.count == 32, let row = memberKeys[token], row.room == room else { throw Issue.scope }
            return row.member
        }
    }

    func authorizedMessageKey(for token: String) -> MessageKey? {
        try? resolveMessage(token)
    }

    func tokenForReadableMessage(_ key: MessageKey) -> String? {
        guard isAuthorized, allowedThreads.contains(key.threadID),
              store.localReadMessage(key, thread: key.threadID) != nil else { return nil }
        return messageToken(key)
    }

    struct SyncReplay: Encodable {
        struct Item: Encodable {
            let kind: String
            let date: Date
            let threadId: String
            let messageId: String?
        }

        let status: String
        var items: [Item] = []
        var nextCursor: String? = nil
        var hasMore = false
        let coverage = "local_only"
    }

    func syncEvents(after cursor: String?, newest: Bool, limit: Int) throws -> SyncReplay {
        try check(limit)
        guard !newest || cursor == nil else { throw Issue.invalidQuery }
        let scope = Set(currentThreads().keys)
        guard !scope.isEmpty else { throw Issue.scope }
        guard let journal = store.snapshot.syncJournal, let first = journal.events.first?.id,
              let last = journal.events.last?.id else {
            return .init(status: cursor == nil ? "ready" : "cursor_invalid")
        }
        let codec = try LocalSyncReplayCursor(journal: journal, account: store.snapshot.account, threads: scope)
        let after: UInt64
        if let cursor {
            guard let value = codec.decode(cursor), value <= last else { return .init(status: "cursor_invalid") }
            guard value >= first - 1 else { return .init(status: "cursor_expired") }
            after = value
        } else {
            after = newest ? last : first - 1
        }
        var through = after
        var items: [SyncReplay.Item] = []
        var hasMore = false
        for event in journal.events where event.id > after {
            if let thread = event.message?.threadID ?? event.thread, scope.contains(thread),
               store.canReadLocalThread(thread) {
                let kind: String
                switch event.kind {
                case .messageCommitted: kind = "message.committed"
                case .messageUpdated: kind = "message.updated"
                case .messageRecalled: kind = "message.recalled"
                case .groupUpdated: kind = "group.updated"
                case .contactUpdated, .contactRemoved:
                    through = event.id
                    continue
                }
                guard items.count < limit else { hasMore = true; break }
                let messageId = event.message.flatMap { key in
                    store.localReadMessage(key, thread: thread) != nil ? messageToken(key) : nil
                }
                items.append(.init(kind: kind, date: event.timestamp, threadId: threadToken(thread), messageId: messageId))
            }
            through = event.id
        }
        return try .init(status: "ready", items: items, nextCursor: codec.encode(through), hasMore: hasMore)
    }

    private func resolveMessage(_ id: String) throws -> MessageKey {
        guard isAuthorized else { throw Issue.scope }
        guard id.utf8.count == 36, let token = UUID(uuidString: id), let key = messageKeys[token],
              allowedThreads.contains(key.threadID), store.canReadLocalThread(key.threadID)
        else { throw Issue.unavailableMessage }
        return key
    }

    private func messages(term: String?, thread: String?, limit: Int, cursor: String?) throws -> Page<Message> {
        let chats = currentThreads()
        let permitted = thread.map { chats[$0] == nil ? Set<String>() : [$0] } ?? Set(chats.keys)
        let rows = store.localArchiveRows(in: permitted)
        let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
        return try page(.messages(term: term, thread: thread), limit: limit, cursor: cursor) {
            rows.lazy.filter { row in
                term.map { LocalConversationReader.searchableBody(row, in: self.store).localizedStandardContains($0) } ?? true
            }.sorted {
                ($0.timestamp, $0.threadID, $0.id) > ($1.timestamp, $1.threadID, $1.id)
            }.map { .message($0.key) }
        } project: { key in
            guard case .message(let id) = key, let row = byKey[id], let chat = chats[id.threadID] else { return nil }
            return self.messageView(row, chat: chat)
        }
    }

    /// A cursor advances over a frozen membership/order of IDs, never frozen
    /// message contents. Deleted or inaccessible rows are skipped at read time.
    private func savedPosition(_ cursor: String, for request: Request,
                               at now: ContinuousClock.Instant) throws -> (UUID, Slice, Int) {
        guard cursor.utf8.count == 36, let token = UUID(uuidString: cursor), let mark = cursors[token],
              let saved = slices[mark.slice], saved.expiry > now, saved.request == request
        else { throw Issue.invalidCursor }
        return (mark.slice, saved, mark.offset)
    }

    private func page<T: Codable>(_ request: Request, limit: Int, cursor: String?,
                                 create: () -> [Key], project: (Key) -> T?) throws -> Page<T> {
        let now = ContinuousClock.now
        let slice: Slice, id: UUID
        var offset = 0
        if let cursor {
            (id, slice, offset) = try savedPosition(cursor, for: request, at: now)
        } else {
            slice = .init(request: request, keys: create(), expiry: now + .seconds(300))
            id = UUID()
            if slice.keys.count > limit {
                slices[id] = slice
                sliceOrder.append(id)
                if sliceOrder.count > 6 {
                    let evicted = sliceOrder.removeFirst()
                    slices.removeValue(forKey: evicted)
                    let tokens = cursors.keys.filter { cursors[$0]?.slice == evicted }
                    for token in tokens { cursors.removeValue(forKey: token) }
                    cursorOrder.removeAll { cursors[$0] == nil }
                }
            }
        }

        var items: [T] = []
        while offset < slice.keys.count && items.count < limit {
            if let row = project(slice.keys[offset]) { items.append(row) }
            offset += 1
        }
        var next: String?
        if offset < slice.keys.count {
            let token = UUID()
            cursors[token] = .init(slice: id, offset: offset)
            cursorOrder.append(token)
            if cursorOrder.count > 64 { cursors.removeValue(forKey: cursorOrder.removeFirst()) }
            next = token.uuidString
        }
        return .init(items: items, nextCursor: next, sourceGeneration: generation)
    }

    private func threadView(_ chat: Chat) -> Thread {
        let kind = ConversationCategory.peerFamily(chat.id) == 2 ? "group" : "conversation"
        return .init(id: threadToken(chat.id), title: store.currentTitle(chat), kind: kind, unreadCount: store.unread(in: chat.id))
    }

    private func threadToken(_ thread: String) -> String {
        let token = threadTokens[thread] ?? UUID()
        threadTokens[thread] = token
        threadKeys[token] = thread
        return token.uuidString
    }

    private func messageToken(_ key: MessageKey) -> String {
        if messageTokens.count >= 8_192 && messageTokens[key] == nil {
            messageTokens.removeAll(keepingCapacity: true)
            messageKeys.removeAll(keepingCapacity: true)
        }
        let token = messageTokens[key] ?? UUID()
        messageTokens[key] = token
        messageKeys[token] = key
        return token.uuidString
    }

    private func messageView(_ row: ChatMessage, chat: Chat, detailed: Bool = false) -> Message {
        return .init(thread: threadView(chat), record: LocalConversationReader.project(row, id: messageToken(row.key), in: store),
                     previewKind: PreviewKind.incoming(row)?.0, quote: quoteView(row, detailed: detailed),
                     link: detailed ? webCard(row.attachedLink) : nil)
    }

    private func quoteView(_ row: ChatMessage, detailed: Bool) -> Quote? {
        guard isAuthorized, allowedThreads.contains(row.threadID) && store.canReadLocalThread(row.threadID),
              let context = store.quoteContext(for: row) else { return nil }
        let original: String?
        if let source = context.original, source.threadID == row.threadID, store.isLocalReadRecord(source) {
            original = messageToken(source.key)
        } else { original = nil }
        let sourceText = context.excerpt?.text
        let prefix = sourceText.map { $0.utf8.prefix(640) }
        let text = prefix.flatMap { bytes in
            (0...min(3, bytes.count)).lazy.compactMap { String(bytes: bytes.dropLast($0), encoding: .utf8) }.first
        }
        return .init(state: context.state.rawValue, kind: context.excerpt?.kind, text: text,
                     textTruncated: context.excerpt?.truncated == true || (sourceText?.utf8.count ?? 0) > 640,
                     originalMessageId: original,
                     embeddedVariants: context.excerpt.map(\.mediaVariants).flatMap { $0.isEmpty ? nil : $0 },
                     link: detailed ? webCard(context.excerpt?.link) : nil)
    }

    private func webCard(_ card: LinkCard?) -> WebCard? {
        guard allowWebLinks, let card, card.isValid, let address = card.destination
        else { return nil }
        return .init(kind: card.kind, title: card.title, summary: card.summary, source: card.source,
                     url: address.absoluteString)
    }
}
