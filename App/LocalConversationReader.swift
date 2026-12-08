import Foundation

struct LocalMediaStatus: Codable {
    /// MCP's upstream quality vocabulary resolves to one of the phone's
    /// actual representations, not to an interchangeable delivery format.
    enum Quality: String, CaseIterable {
        case best, original, standard, thumbnail, normal, encoded

        func candidates(in available: [Variant]) -> [Variant] {
            let preferred: [Variant]
            switch self {
            case .best:
                if available.contains(.channels) { return [.channels] }
                preferred = [.originalImage, .standardImage, .thumbnail, .originalPreview,
                             .standardVideo, .originalVideo, .voice, .channels, .channelsCover, .file, .sticker]
            case .original: preferred = [.originalImage, .originalVideo, .file, .sticker]
            case .standard: preferred = [.standardImage]
            case .thumbnail: preferred = [.thumbnail, .channelsCover]
            case .normal: preferred = [.standardVideo, .voice, .channels]
            case .encoded: preferred = [.voiceEncoded]
            }
            return preferred.filter { available.contains($0) }
        }
    }

    enum Variant: String, Codable, Identifiable {
        case file, originalImage, standardImage, thumbnail, originalPreview
        case standardVideo, originalVideo, voice, voiceEncoded, sticker, stickerThumbnail, channels, channelsCover
        var id: Self { self }

        var representation: String {
            switch self {
            case .standardImage, .thumbnail, .originalPreview, .channelsCover, .stickerThumbnail: "still_preview"
            case .voice: "decoded_audio"
            case .voiceEncoded: "encoded_audio"
            case .file, .originalImage, .sticker: "original_bytes"
            case .standardVideo, .originalVideo, .channels: "verified_video"
            }
        }

        var cacheSlot: AutomaticMediaItem.Slot.Kind? {
            switch self {
            case .file: .file
            case .originalImage: .original
            case .standardImage: .preview(.standard)
            case .thumbnail: .preview(.thumbnail)
            case .originalPreview: .preview(.original)
            case .standardVideo: .movie(.standard)
            case .originalVideo: .movie(.original)
            case .voice: .voice
            case .sticker: .sticker
            case .stickerThumbnail: .stickerThumbnail
            case .channels, .channelsCover, .voiceEncoded: nil
            }
        }

        init?(_ slot: AutomaticMediaItem.Slot.Kind) {
            switch slot {
            case .file: self = .file
            case .original: self = .originalImage
            case .movie(.standard): self = .standardVideo
            case .movie(.original): self = .originalVideo
            case .preview(.standard): self = .standardImage
            case .preview(.thumbnail): self = .thumbnail
            case .preview(.original): self = .originalPreview
            case .voice: self = .voice
            case .sticker: self = .sticker
            case .stickerThumbnail: self = .stickerThumbnail
            case .moviePoster: return nil
            }
        }
    }

    enum State: String, Codable {
        case ready, verifying, downloading, queued, offered, unavailable, connectionLimit
        case unsupported, notAttachment, recalled
    }

    struct Copy: Codable, Identifiable {
        let variant: Variant
        let state: State
        let bytes: UInt64?
        let total: UInt64?
        var id: Variant { variant }
    }

    struct Observation {
        var originalAvailable = false
        var channelsCoverAvailable = false
        var ready: Set<Variant> = []
        var queued: Set<Variant> = []
        var activity: [Variant: AutomaticMediaActivity.Phase] = [:]
    }

    let messageId: String
    let state: State
    let copies: [Copy]

    static func project(_ row: ChatMessage, id: String, observation: Observation) -> Self {
        var variants: [Variant] = []
        let hasMedia: Bool
        if let picture = row.attachedImage {
            hasMedia = true
            if picture.isValid, picture.protectedPacket != nil {
                variants = picture.variants.compactMap { Variant(.preview($0)) }
                if observation.originalAvailable { variants.append(.originalImage) }
            }
        } else if let file = row.attachedFile {
            hasMedia = true
            if file.isValid, file.protectedPacket != nil { variants = [.file] }
        } else if let video = row.attachedVideo {
            hasMedia = true
            if video.isValid, video.protectedPacket != nil {
                variants = video.copies.compactMap { Variant(.movie($0.kind)) }
            }
        } else if let voice = row.attachedVoice {
            hasMedia = true
            if voice.isValid, voice.protectedPacket != nil { variants = [.voice, .voiceEncoded] }
        } else if let sticker = row.attachedSticker {
            hasMedia = true
            if sticker.isValid {
                if sticker.protectedPacket != nil { variants.append(.sticker) }
                if sticker.thumbnailPacket != nil { variants.append(.stickerThumbnail) }
            }
        } else if let link = row.attachedLink, link.kind == .channels {
            hasMedia = true
            if link.isValid {
                if link.channelsPacket != nil { variants.append(.channels) }
                if observation.channelsCoverAvailable, link.coverEvidence != nil { variants.append(.channelsCover) }
            }
        } else {
            hasMedia = false
        }
        let copies = variants.map { variant -> Copy in
            func row(_ state: State, bytes: UInt64? = nil, total: UInt64? = nil) -> Copy {
                .init(variant: variant, state: state, bytes: bytes, total: total)
            }
            if observation.ready.contains(variant) { return row(.ready) }
            switch observation.activity[variant] {
            case .receiving(let bytes, let total): return row(.downloading, bytes: bytes, total: total)
            case .fetching: return row(.downloading)
            case .verifying: return row(.verifying)
            default: break
            }
            if observation.queued.contains(variant) { return row(.queued) }
            switch observation.activity[variant] {
            case .unavailable: return row(.unavailable)
            case .connectionLimit: return row(.connectionLimit)
            default: return row(.offered)
            }
        }
        let order: [State] = [.ready, .verifying, .downloading, .queued, .offered, .connectionLimit, .unavailable]
        let status = order.first { state in copies.contains { $0.state == state } }
            ?? (hasMedia ? .unsupported : .notAttachment)
        return .init(messageId: id, state: status, copies: copies)
    }
}

struct LocalReplyDraft {
    let body: String
    let source: MessageKey
    let quote: QuoteOriginal?
    fileprivate let inbox: ObjectIdentifier

    static func checkedBody(_ input: String) -> String? {
        let body = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body.utf8.count <= 2048,
              !body.unicodeScalars.contains(where: { character in
                  let value = character.value
                  return (CharacterSet.controlCharacters.contains(character) && value != 10 && value != 9) ||
                      [0x061c, 0x200e, 0x200f, 0x2005].contains(value) ||
                      (0x202a...0x202e).contains(value) || (0x2066...0x2069).contains(value)
              }),
              !["@所有人", "＠所有人", "@everyone", "@all", "notify@all"].contains(where: {
                  body.range(of: $0, options: [.caseInsensitive, .widthInsensitive]) != nil
              }) else { return nil }
        return body
    }

    @MainActor
    func stillApplies(in store: DemoStore, thread: String) -> Bool {
        ObjectIdentifier(store) == inbox && source.threadID == thread &&
            store.localReadMessage(source, thread: thread).map(LocalConversationReader.replyable) == true &&
            (quote.map { $0.key == source && store.quoteOriginal(source) == $0 } ?? true)
    }

    @MainActor
    func permitsQuote(_ target: MessageKey?, in store: DemoStore, thread: String) -> Bool {
        target == quote?.key && stillApplies(in: store, thread: thread)
    }

    func removingQuote() -> Self {
        .init(body: body, source: source, quote: nil, inbox: inbox)
    }

    @MainActor
    func canFill(_ editor: String, hasContext: Bool, in store: DemoStore, thread: String) -> Bool {
        editor.isEmpty && !hasContext && stillApplies(in: store, thread: thread)
    }
}

/// A calendar day is half-open and uses the device time zone, including DST.
struct LocalConversationDay: Equatable, Sendable {
    let start: Date
    let end: Date

    init?(_ date: Date, calendar: Calendar) {
        guard date.timeIntervalSinceReferenceDate.isFinite,
              let interval = calendar.dateInterval(of: .day, for: date),
              interval.start < interval.end else { return nil }
        start = interval.start
        end = interval.end
    }

    func contains(_ date: Date) -> Bool { date >= start && date < end }
}

/// Read capabilities are created by the foreground UI, never by a tool argument.
@MainActor
final class LocalConversationReader {
    enum Issue: Error, Equatable { case expiredScope, invalidQuery, invalidCursor, unavailableMessage }

    struct Record: Codable, Identifiable, Sendable {
        let id: String
        let date: Date
        let direction: String
        let kind: String
        let body: String
        let bodyTruncated: Bool
    }

    struct Page: Codable {
        let sourceGeneration: UUID
        let coverage: String
        let messages: [Record]
        let nextCursor: String?
    }

    struct ReplySeed {
        let incoming: Record
        fileprivate let generation: UUID
        fileprivate let recalls: Set<MessageKey>
    }

    private struct Boundary: Comparable, Sendable {
        let date: TimeInterval
        let key: String
        nonisolated init(_ row: ChatMessage) { date = row.timestamp; key = row.id }
        nonisolated static func < (a: Self, b: Self) -> Bool { (a.date, a.key) < (b.date, b.key) }
    }

    private struct Cursor {
        let query: String?
        let day: LocalConversationDay?
        let before: Boundary
        let expiry: ContinuousClock.Instant
    }

    private let store: DemoStore
    private let thread: String
    private let permitsRead: () -> Bool
    private let observeMedia: (ChatMessage) -> LocalMediaStatus.Observation
    private let sourceGeneration = UUID()
    private var forward: [MessageKey: UUID] = [:]
    private var reverse: [UUID: MessageKey] = [:]
    private var cursors: [UUID: Cursor] = [:]
    private var cursorOrder: [UUID] = []
    private var revoked = false

    init(store: DemoStore, thread: String,
         observeMedia: @escaping (ChatMessage) -> LocalMediaStatus.Observation = { _ in .init() },
         permitsRead: @escaping () -> Bool) {
        self.store = store
        self.thread = thread
        self.permitsRead = permitsRead
        self.observeMedia = observeMedia
    }

    var isAuthorized: Bool { !revoked && permitsRead() && store.canReadLocalThread(thread) }
    var recallRevision: Set<MessageKey> {
        Set((store.snapshot.recalled ?? []).filter { $0.threadID == thread })
    }

    func revoke() {
        revoked = true
        forward.removeAll()
        reverse.removeAll()
        cursors.removeAll()
        cursorOrder.removeAll()
    }

    func history(limit: Int = 20, cursor: String? = nil) throws -> Page {
        try read(query: nil, limit: limit, cursor: cursor)
    }

    func search(_ input: String, limit: Int = 20, cursor: String? = nil) throws -> Page {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 256 else { throw Issue.invalidQuery }
        return try read(query: query, limit: limit, cursor: cursor)
    }

    // The calendar filter belongs to the native panel, not the model tools.
    func browseDay(_ day: LocalConversationDay, matching input: String = "",
                   limit: Int = 20, cursor: String? = nil) throws -> Page {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.utf8.count <= 256 else { throw Issue.invalidQuery }
        return try read(query: query.isEmpty ? nil : query, day: day, limit: limit, cursor: cursor)
    }

    func readPage(query input: String?, day: LocalConversationDay? = nil, limit: Int = 20,
                  cursor: String? = nil) async throws -> Page {
        let query = input?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let query, query.isEmpty || query.utf8.count > 256 { throw Issue.invalidQuery }
        let before = try readBoundary(query: query, day: day, limit: limit, cursor: cursor, now: .now)
        let thread = self.thread
        for _ in 0..<2 {
            let revision = store.inboxSearchRevision
            let selected = await store.readInboxInBackground(revision: revision, permitted: { self.isAuthorized }) { snapshot in
                Self.select(in: snapshot, thread: thread, query: query, day: day, before: before, limit: limit)
            }
            try Task.checkCancellation()
            guard isAuthorized else { throw Issue.expiredScope }
            guard let selected, store.inboxSearchRevision == revision else { continue }
            let now = ContinuousClock.now
            _ = try readBoundary(query: query, day: day, limit: limit, cursor: cursor, now: now)
            return publish(selected, query: query, day: day, limit: limit, now: now)
        }
        throw Issue.expiredScope
    }

    func message(_ id: String) throws -> Record {
        let key = try resolvedKey(id)
        guard let row = store.localReadMessage(key, thread: thread) else { throw Issue.unavailableMessage }
        return project(row, id: id)
    }

    func media(_ id: String) throws -> LocalMediaStatus {
        let key = try resolvedKey(id)
        if store.isRecalled(key) { return .init(messageId: id, state: .recalled, copies: []) }
        guard let row = store.localReadMessage(key, thread: thread) else { throw Issue.unavailableMessage }
        return .project(row, id: id, observation: observeMedia(row))
    }

    static func replyable(_ row: ChatMessage) -> Bool {
        !row.outgoing && !row.isLocal && !row.isSystemNotice && row.callHistory == nil &&
            !row.isUnsupportedApplicationMessage &&
            row.attachedImage == nil && row.attachedVideo == nil &&
            row.attachedFile == nil && row.attachedVoice == nil && row.attachedSticker == nil &&
            row.attachedLink == nil && row.attachedForward == nil && !row.hasStaticCard &&
            !row.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func replySeed(_ id: String) -> ReplySeed? {
        guard let key = try? resolvedKey(id) else { return nil }
        return replySeed(for: key)
    }

    /// The foreground conversation can nominate one message without fetching
    /// a page first. Recheck the exact key before minting the scoped handle.
    func replySeed(for key: MessageKey) -> ReplySeed? {
        guard isAuthorized, key.threadID == thread, let row = store.localReadMessage(key, thread: thread),
              Self.replyable(row) else { return nil }
        return .init(incoming: project(row, id: messageID(key)),
                     generation: sourceGeneration, recalls: recallRevision)
    }

    fileprivate func replySource(_ seed: ReplySeed) -> MessageKey? {
        guard seed.generation == sourceGeneration, seed.recalls == recallRevision,
              let key = try? resolvedKey(seed.incoming.id),
              let row = store.localReadMessage(key, thread: thread), Self.replyable(row),
              project(row, id: seed.incoming.id).body == seed.incoming.body else { return nil }
        return key
    }

    func availableQuote(for seed: ReplySeed) -> QuoteOriginal? {
        guard let key = replySource(seed) else { return nil }
        return store.quoteOriginal(key)
    }

    func replyDraft(_ proposed: String, for seed: ReplySeed, includeQuote: Bool = false) -> LocalReplyDraft? {
        guard let key = replySource(seed),
              let body = LocalReplyDraft.checkedBody(proposed) else { return nil }
        let quote = includeQuote ? store.quoteOriginal(key) : nil
        if includeQuote && quote == nil { return nil }
        return .init(body: body, source: key, quote: quote, inbox: ObjectIdentifier(store))
    }

    fileprivate func originalKey(_ id: String) -> MessageKey? {
        guard let key = try? resolvedKey(id), store.localReadMessage(key, thread: thread) != nil else { return nil }
        return key
    }

    private func resolvedKey(_ id: String) throws -> MessageKey {
        guard isAuthorized else { throw Issue.expiredScope }
        guard id.utf8.count == 36, let token = UUID(uuidString: id), let key = reverse[token],
              key.threadID == thread else { throw Issue.unavailableMessage }
        return key
    }

    // The panel separately checks isAuthorized before displaying any row.
    fileprivate func wasRecalled(_ id: String) -> Bool {
        guard let token = UUID(uuidString: id), let key = reverse[token] else { return true }
        return store.isRecalled(key)
    }

    private func readBoundary(query: String?, day: LocalConversationDay?, limit: Int, cursor: String?,
                              now: ContinuousClock.Instant) throws -> Boundary? {
        guard isAuthorized else { throw Issue.expiredScope }
        guard (1...50).contains(limit) else { throw Issue.invalidQuery }
        guard let cursor else { return nil }
        guard cursor.utf8.count == 36, let token = UUID(uuidString: cursor), let saved = cursors[token],
              saved.expiry > now, saved.query == query, saved.day == day else { throw Issue.invalidCursor }
        return saved.before
    }

    private struct Candidate: Sendable {
        let key: MessageKey
        let boundary: Boundary
        let text: Record
    }

    nonisolated private static func select(in reader: DemoStore, thread: String, query: String?,
                                          day: LocalConversationDay?, before: Boundary?, limit: Int) -> [Candidate] {
        reader.history(thread).lazy.filter { row in
            !Task.isCancelled && (day.map { $0.contains(row.date) } ?? true) &&
                (before.map { Boundary(row) < $0 } ?? true) && reader.isLocalReadRecord(row) &&
                (query.map { Self.searchableBody(row, in: reader).localizedStandardContains($0) } ?? true)
        }.sorted { Boundary($0) > Boundary($1) }.prefix(limit + 1)
            .map { .init(key: $0.key, boundary: Boundary($0), text: Self.project($0, id: "", in: reader)) }
    }

    private func read(query: String?, day: LocalConversationDay? = nil, limit: Int, cursor: String?) throws -> Page {
        let now = ContinuousClock.now
        let before = try readBoundary(query: query, day: day, limit: limit, cursor: cursor, now: now)
        let rows = Self.select(in: store, thread: thread, query: query, day: day, before: before, limit: limit)
        return publish(rows, query: query, day: day, limit: limit, now: now)
    }

    private func publish(_ rows: [Candidate], query: String?, day: LocalConversationDay?, limit: Int,
                         now: ContinuousClock.Instant) -> Page {
        let selected = rows.prefix(limit)
        let next = rows.count > limit
            ? selected.last.map { rememberCursor(query, day: day, before: $0.boundary, at: now) } : nil
        return .init(sourceGeneration: sourceGeneration, coverage: "local_only",
                     messages: selected.map {
                         let preview = $0.text
                         return .init(id: messageID($0.key), date: preview.date, direction: preview.direction,
                                      kind: preview.kind, body: preview.body, bodyTruncated: preview.bodyTruncated)
                     }, nextCursor: next)
    }

    private func rememberCursor(_ query: String?, day: LocalConversationDay?, before: Boundary,
                                at now: ContinuousClock.Instant) -> String {
        let token = UUID()
        cursors[token] = .init(query: query, day: day, before: before, expiry: now + .seconds(300))
        cursorOrder.append(token)
        if cursorOrder.count > 32 { cursors.removeValue(forKey: cursorOrder.removeFirst()) }
        return token.uuidString
    }

    private func messageID(_ key: MessageKey) -> String {
        if let previous = forward[key] { return previous.uuidString }
        if forward.count >= 8_192 {
            forward.removeAll(keepingCapacity: true)
            reverse.removeAll(keepingCapacity: true)
        }
        let id = UUID()
        forward[key] = id
        reverse[id] = key
        return id.uuidString
    }

    nonisolated private static func kind(_ row: ChatMessage) -> String {
        if row.isUnsupportedApplicationMessage { return "unsupported" }
        if row.isSystemNotice { return "system" }
        if row.callHistory != nil { return "call" }
        if row.attachedImage != nil { return "image" }
        if row.attachedVideo != nil { return "video" }
        if row.attachedVoice != nil { return "voice" }
        if row.attachedFile != nil { return "file" }
        if row.attachedSticker != nil { return "sticker" }
        if row.attachedForward != nil { return "forwarded" }
        if row.attachedLink != nil { return "link" }
        if row.attachedLocation != nil { return "location" }
        if row.attachedContact != nil { return "contact" }
        return "text"
    }

    nonisolated static func searchableBody(_ row: ChatMessage, in store: DemoStore) -> String {
        // Non-text rows carry only a type description, never raw attachment
        // data, URLs, coordinates, executable markup or an attachment path.
        switch kind(row) {
        case "image": "图片"
        case "video": "视频"
        case "voice": "语音"
        case "file": "文件"
        case "sticker": "表情"
        case "forwarded": "合并转发"
        case "link": "链接"
        case "location": "位置"
        case "contact": "联系人名片"
        default: store.displayBody(row)
        }
    }

    private func project(_ row: ChatMessage, id: String) -> Record {
        Self.project(row, id: id, in: store)
    }

    nonisolated static func project(_ row: ChatMessage, id: String, in store: DemoStore) -> Record {
        let text = searchableBody(row, in: store)
        let maximum = 640
        let clean = text.utf8.prefix(maximum)
        // Keep the result at the byte limit even if a UTF-8 scalar spans it.
        let body = (0...min(3, clean.count)).lazy.compactMap {
            String(bytes: clean.dropLast($0), encoding: .utf8)
        }.first ?? ""
        return .init(id: id, date: row.date, direction: row.isSystemNotice ? "system" : (row.outgoing ? "outgoing" : "incoming"),
                     kind: kind(row), body: body, bodyTruncated: text.utf8.count > maximum)
    }
}
