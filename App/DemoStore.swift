import ChatCore
import Compression
import CryptoKit
import Darwin
import Foundation
import Observation

typealias MessageKey = ChatCore.MessageKey
typealias InboxError = ChatCore.InboxError

private func safeCardText(_ value: String, max: Int) -> Bool {
    value.utf8.count <= max &&
    value.unicodeScalars.contains { !$0.properties.isWhitespace } &&
    !value.unicodeScalars.contains { scalar in
        scalar.properties.generalCategory == .control ||
            [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
            (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}

struct SharedContactCard: Codable, Equatable {
    let username: String
    let nickname: String?
    var alias: String? = nil
    var avatarUrl: String? = nil
    var avatarURL: String? = nil
    var authIconType: Int? = nil
    var certInfo: String? = nil
    var cardKind: String? = nil
    var canAddFriend: Bool? = nil
    var forwardInfo: ForwardContactInfo? = nil
    var hasTicket: Bool? = nil
    var protectedPacket: Data? = nil

    var headline: String { nickname ?? username }
    var isValid: Bool {
        safeCardText(username, max: 256) && !username.unicodeScalars.contains { $0.properties.isWhitespace } &&
            (nickname.map { safeCardText($0, max: 4096) } ?? true) &&
            (alias.map { safeCardText($0, max: 256) } ?? true) &&
            (avatarUrl.map { $0.utf8.count <= 2048 && ($0.hasPrefix("https://") || $0.hasPrefix("http://")) } ?? true) &&
            (forwardInfo.map { $0.matches(self) } ?? true) &&
            (protectedPacket.map { !$0.isEmpty && $0.count <= 24 * 1024 } ?? true)
    }

    func matches(_ term: String) -> Bool {
        username.localizedStandardContains(term) || nickname?.localizedStandardContains(term) == true ||
            alias?.localizedStandardContains(term) == true
    }
}

struct StaticLocationCard: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    let name: String?
    let address: String?
    let scale: Int32?
    let mapType: String?
    let poiId: String?
    let coordinateSystem: String

    var headline: String { name ?? address ?? "位置标记" }
    var isValid: Bool {
        coordinateSystem == "unknown" && latitude.isFinite && longitude.isFinite &&
            (-90...90).contains(latitude) && (-180...180).contains(longitude) &&
            [name, address].compactMap { $0 }.allSatisfy { safeCardText($0, max: 4096) } &&
            [mapType, poiId].compactMap { $0 }.allSatisfy { safeCardText($0, max: 1024) }
    }

    func matches(_ term: String) -> Bool {
        [name, address].compactMap { $0 }.contains { $0.localizedStandardContains(term) }
    }
}

struct CallHistorySummary: Codable, Equatable {
    static let title = "语音/视频通话"
    let detail: String?

    var searchableText: String { detail.map { Self.title + " · " + $0 } ?? Self.title }
    var valid: Bool {
        detail.map { safeCardText($0, max: 512) && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !$0.contains("<") && !$0.contains(">") } ?? true
    }
}

struct EmbeddedQuoteExcerpt: Codable, Equatable {
    enum Kind: String, Codable {
        case text, image, sticker, contact, location, link, file, forwarded, channels

        var title: String {
            switch self {
            case .text: "文字"
            case .image: "图片"
            case .sticker: "表情"
            case .contact: "联系人名片"
            case .location: "位置"
            case .link: "链接"
            case .file: "文件"
            case .forwarded: "合并转发"
            case .channels: "视频号"
            }
        }
    }
    let kind: Kind
    let text: String?
    let truncated: Bool
    var image: AttachedPicture? = nil
    var sticker: AttachedSticker? = nil
    var link: LinkCard? = nil

    var isValid: Bool {
        if let image, kind != .image || !image.isValid || image.protectedPacket == nil { return false }
        if let sticker, kind != .sticker || !sticker.isValid || !sticker.hasRenderableSource { return false }
        if let link {
            guard kind == .link, link.kind != .channels, link.isValid, link.destination != nil,
                  link.thumbnailURL == nil, link.channelsPacket == nil, link.channelsCoverPacket == nil,
                  link.hasChannelsCover == nil, link.durationSeconds == nil, link.music == nil,
                  (link.title?.utf8.count ?? 0) <= 1024, (link.summary?.utf8.count ?? 0) <= 1024,
                  (link.source?.utf8.count ?? 0) <= 256 else { return false }
        }
        if text == nil { return kind != .text && !truncated }
        guard let text, kind != .image, kind != .sticker, (1...1024).contains(text.utf8.count),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("<"), !text.contains(">") else { return false }
        return !text.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (scalar.properties.generalCategory == .control && ![9, 10].contains(value)) ||
                [0x061C, 0x200E, 0x200F].contains(value) || (0x202A...0x202E).contains(value) ||
                (0x2066...0x2069).contains(value)
        }
    }

    var label: String { text.map { $0 + (truncated ? "…" : "") } ?? kind.title }
    var mediaBytes: Int { image?.protectedPacket?.count ?? sticker?.packetBytes ?? 0 }
    var textBudget: Int { 64 + (text?.utf8.count ?? 0) }
    var linkBudget: Int {
        guard let link else { return 0 }
        return 64 + [link.title, link.summary, link.source, link.url].reduce(0) { $0 + ($1?.utf8.count ?? 0) }
    }
    var mediaVariants: [LocalMediaStatus.Variant] {
        if let image {
            return image.variants.flatMap { variant -> [LocalMediaStatus.Variant] in
                switch variant {
                case .original: return [.originalPreview, .originalImage]
                case .standard: return [.standardImage]
                case .thumbnail: return [.thumbnail]
                }
            }
        }
        guard let sticker else { return [] }
        return (sticker.protectedPacket == nil ? [] : [.sticker]) +
            (sticker.thumbnailPacket == nil ? [] : [.stickerThumbnail])
    }

    func mergingEvidence(from other: Self) -> Self? {
        guard kind == other.kind, text == other.text, truncated == other.truncated,
              image == nil || other.image == nil || image == other.image,
              sticker == nil || other.sticker == nil || sticker == other.sticker ||
                other.sticker.map({ candidate in sticker.map { candidate.enriches($0) } == true }) == true,
              link == nil || other.link == nil || link == other.link else { return nil }
        var result = self
        result.image = image ?? other.image
        result.sticker = other.sticker ?? sticker
        result.link = link ?? other.link
        return result
    }

    mutating func removeMedia() { image = nil; sticker = nil }
}

struct PaymentUpdate: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case transfer, redPacket }
    let thread: String
    let key: String
    let sourceID: String
    let sequence: UInt32?
    let stamp: UInt32
    let kind: Kind
    var status: UInt8
    var receive: UInt8?

    func isValid(for account: String) -> Bool {
        guard thread != account, DirectoryCache.validID(thread), Self.validKey(key),
              TextDelivery.validServerID(sourceID), stamp > 0, sequence != 0 else { return false }
        return kind == .transfer ? (2...5).contains(status) && receive == nil
                                 : (3...6).contains(status) && receive.map { $0 <= 2 } == true
    }

    static func validKey(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func indexKey(thread: String, key: String) -> String { thread + "\u{0}" + key }
    var indexKey: String { Self.indexKey(thread: thread, key: key) }

    func isLater(than old: Self) -> Bool {
        if sourceID == old.sourceID {
            guard let sequence, let prior = old.sequence else { return false }
            return sequence > prior
        }
        if stamp != old.stamp { return stamp > old.stamp }
        if let sequence, let prior = old.sequence, sequence != prior { return sequence > prior }
        return (UInt64(sourceID) ?? 0) > (UInt64(old.sourceID) ?? 0)
    }

    func merging(_ later: Self) -> Self {
        guard key == later.key, thread == later.thread, kind == later.kind,
              later.isLater(than: self) else { return self }
        var result = later
        if kind == .redPacket {
            if status == 4 { result.status = 4 }
            if later.receive == 0 { result.receive = receive }
        } else if later.status == 2 && [3, 4, 5].contains(status) {
            result.status = status
        }
        return result
    }

    func label(outgoing: Bool) -> String? {
        switch kind {
        case .transfer:
            switch status {
            case 2: return "已过期"
            case 3: return "已收款"
            case 4: return "已拒收"
            case 5: return "已收款（延迟到账）"
            default: return nil
            }
        case .redPacket:
            let received = !outgoing && receive == 2
            let group = thread.hasSuffix("@chatroom") || thread.hasSuffix("@im.chatroom")
            switch status {
            case 6: return "已过期"
            case 5: return received ? "已领取" : "已过期"
            case 3: return received ? "已领取" : nil
            case 4: return received || (!group && !outgoing) ? "已领取" : "已领完"
            default: return nil
            }
        }
    }
}

struct PaymentCardProjection: Codable, Equatable, Sendable {
    let kind: String
    let amountText: String?
    let title: String?
    let subtitle: String?
    let initialStatus: UInt8?
    let beginTime: UInt64?
    let invalidTime: UInt64?
    let groupAARole: String?
    let payerCount: Int?
    let protectedPacket: Data?

    var isValid: Bool {
        ["transfer", "redPacket", "groupAA"].contains(kind) &&
            (protectedPacket.map { !$0.isEmpty && $0.count <= 32 * 1024 } ?? true)
    }
}

struct ApplicationMessageProjection: Codable, Equatable {
    static let unsupportedBody = "暂不支持的消息"

    let subtype: UInt32
    let placeholder: Bool
    var expansionPacket: Data? = nil
    var paymentKey: String? = nil
    var paymentState: PaymentUpdate? = nil
    var paymentRole: String? = nil
    var paymentCard: PaymentCardProjection? = nil

    func validates(body: String) -> Bool {
        guard (1...UInt32(Int32.max)).contains(subtype) else { return false }
        if let paymentCard, !paymentCard.isValid { return false }
        if let expansionPacket {
            guard placeholder, subtype == 40, !expansionPacket.isEmpty, expansionPacket.count <= 32 * 1024 else { return false }
        }
        if let paymentKey {
            guard !placeholder, [2000, 2001].contains(subtype), PaymentUpdate.validKey(paymentKey),
                  paymentRole == nil else { return false }
        }
        if let paymentState {
            guard paymentState.key == paymentKey,
                  paymentState.kind == (subtype == 2000 ? .transfer : .redPacket) else { return false }
        }
        if let paymentRole {
            guard !placeholder, subtype == 2001, paymentKey == nil,
                  ["creator", "payer", "notInvolved"].contains(paymentRole) else { return false }
        }
        if placeholder { return body == Self.unsupportedBody }
        guard [1, 17, 24, 33, 36, 63, 74, 87, 2000, 2001].contains(subtype) || ForwardRichInfo.publicFallback(subtype),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf8.count <= 16 * 1024 + 64
        else { return false }
        return !body.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (scalar.properties.generalCategory == .control && ![9, 10].contains(value)) ||
                [0x061C, 0x200E, 0x200F].contains(value) ||
                (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value)
        }
    }
}

struct PatNotice: Codable, Equatable, Sendable {
    let fromUser: String
    let pattedUser: String
    let template: String
    let patSuffix: String?
    var clientMessageId: String? = nil
    var localId: UInt32? = nil
}

struct ReplacedUploadNotice: Codable, Equatable {
    let fileMessageID: String
    let replacedAt: TimeInterval
}

struct GroupNoteEntry: Codable, Equatable, Sendable {
    let senderId: String?
    let createdAt: UInt64?
    let text: String
}

struct GroupNotePayload: Codable, Equatable, Sendable {
    let noteId: String
    let title: String?
    let format: String?
    let extra: String?
    let authorId: String?
    let entries: [GroupNoteEntry]
    let complete: Bool
}

struct ChatMessage: Codable, Identifiable, Equatable {
    let id: String
    let threadID: String
    let body: String
    let outgoing: Bool
    let timestamp: TimeInterval
    var delivery: TextDelivery? = nil
    var quoteServerID: String? = nil
    var embeddedQuote: EmbeddedQuoteExcerpt? = nil
    var mentionIDs: [String]? = nil
    var localMentionEveryone: Bool? = nil
    var groupSenderID: String? = nil
    var attachedImage: AttachedPicture? = nil
    var attachedFile: AttachedFile? = nil
    var attachedVideo: AttachedVideo? = nil
    var attachedVoice: AttachedVoice? = nil
    var attachedSticker: AttachedSticker? = nil
    var localPicture: Bool? = nil
    var originalPhotoSource: OriginalPhotoSource? = nil
    var imageGroupID: String? = nil
    var imageGroupCount: Int? = nil
    var attachedLink: LinkCard? = nil
    var attachedForward: ForwardedRecord? = nil
    var attachedContact: SharedContactCard? = nil
    var attachedLocation: StaticLocationCard? = nil
    var attachedGroupNote: GroupNotePayload? = nil
    var systemNoticeType: Int? = nil
    var patNotice: PatNotice? = nil
    var countsAsUnread: Bool? = nil
    var recallWindowSeconds: Int? = nil
    var overwriteNewMsgId: String? = nil
    var callHistory: CallHistorySummary? = nil
    var applicationMessage: ApplicationMessageProjection? = nil
    var expandedFromBigXML: Bool? = nil
    var forwardAppType: UInt32? = nil
    var forwardRich: ForwardRichInfo? = nil
    var forwardQuote: ForwardQuoteOrigin? = nil

    var pendingCardPacket: Data? {
        applicationMessage?.expansionPacket ?? attachedForward?.protectedPacket
    }

    var isUnsupportedApplicationMessage: Bool { applicationMessage?.placeholder == true }

    var validRichCard: Bool {
        guard let info = forwardRich else { return true }
        guard info.valid, !isSystemNotice, callHistory == nil, embeddedQuote == nil, quoteServerID == nil, !hasStaticCard,
              localPicture == nil, originalPhotoSource == nil, attachedImage == nil, attachedFile == nil, attachedVideo == nil,
              attachedVoice == nil, attachedSticker == nil, attachedForward == nil else { return false }
        if isLocal { return outgoing && delivery?.forwardBatch?.card == .rich && info.separate && attachedLink == nil &&
            applicationMessage == nil && (body == info.receipt || (delivery?.phase == .accepted && body == "消息已撤回")) }
        guard forwardAppType == info.kind, delivery == nil else { return false }
        if let link=attachedLink {return applicationMessage == nil && ((link.kind == .music && [3, 76].contains(info.kind)) ||
            (link.kind == .video && info.kind == 4) || (link.kind == .channels && info.kind == 51)) }
        return applicationMessage?.subtype == info.kind && applicationMessage?.placeholder == false
    }
    var validApplicationMessage: Bool {
        guard let applicationMessage else { return true }
        return applicationMessage.validates(body: body) && !isLocal && TextDelivery.validServerID(id) &&
            DirectoryCache.validID(threadID) && delivery == nil && !isSystemNotice && callHistory == nil &&
            quoteServerID == nil && embeddedQuote == nil && localMentionEveryone == nil && localPicture == nil &&
            originalPhotoSource == nil && attachedImage == nil && attachedFile == nil && attachedVideo == nil &&
            attachedVoice == nil && attachedSticker == nil && attachedLink == nil && attachedForward == nil &&
            !hasStaticCard
    }

    var validCallHistory: Bool {
        guard let callHistory else { return true }
        return callHistory.valid && !isLocal && TextDelivery.validServerID(id) && DirectoryCache.validID(threadID) &&
            body == CallHistorySummary.title && delivery == nil && !isSystemNotice && quoteServerID == nil &&
            mentionIDs == nil && localMentionEveryone == nil && localPicture == nil && originalPhotoSource == nil &&
            attachedImage == nil && attachedFile == nil && attachedVideo == nil && attachedVoice == nil &&
            attachedSticker == nil && attachedLink == nil && attachedForward == nil && !hasStaticCard
    }

    var isSystemNotice: Bool { systemNoticeType != nil }
    var validSystemNotice: Bool {
        guard let type = systemNoticeType else { return true }
        guard [10_000, 11_000, 10_002, 62].contains(type),
              (!outgoing || patNotice != nil),
              !isLocal, TextDelivery.validServerID(id),
              DirectoryCache.validID(threadID), delivery == nil, quoteServerID == nil, mentionIDs == nil,
              groupSenderID == nil, localMentionEveryone == nil, localPicture == nil, originalPhotoSource == nil,
              attachedImage == nil, attachedFile == nil, attachedVideo == nil, attachedVoice == nil,
              attachedSticker == nil, attachedLink == nil, attachedForward == nil, !hasStaticCard,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              body.utf8.count <= 16 * 1024, !body.contains("<"), !body.contains(">") else { return false }
        return !body.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (scalar.properties.generalCategory == .control && ![9, 10, 13].contains(value)) ||
                [0x061C, 0x200E, 0x200F].contains(value) ||
                (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value)
        }
    }

    var isLocalForwardPreview: Bool {
        guard isLocal, outgoing, body == "合并转发", let record = attachedForward,
              let title = record.title, !title.isEmpty else { return false }
        // The local receipt is a title only, never an authenticated incoming record.
        return record == ForwardedRecord(title: title, summary: nil, truncated: false, locatorHash: nil) &&
            attachedImage == nil && attachedFile == nil && attachedVoice == nil && attachedVideo == nil &&
            attachedSticker == nil && attachedLink == nil && !hasStaticCard && localPicture == nil && originalPhotoSource == nil
    }

    var hasStaticCard: Bool { attachedContact != nil || attachedLocation != nil }
    var validStaticCard: Bool {
        guard hasStaticCard else { return true }
        let localForward = isLocal && outgoing && mentionIDs == nil && embeddedQuote == nil && (
            (delivery?.forwardBatch?.card == .location && attachedContact == nil && attachedLocation != nil) ||
            (delivery?.forwardBatch?.card == .contact && attachedLocation == nil && attachedContact?.forwardInfo != nil &&
                attachedContact?.protectedPacket == nil && attachedContact?.hasTicket == nil))
        guard localForward || (!isLocal && delivery == nil && TextDelivery.validServerID(id)),
              quoteServerID == nil, localPicture == nil, attachedImage == nil,
              attachedFile == nil, attachedVideo == nil, attachedVoice == nil, attachedSticker == nil,
              attachedLink == nil, attachedForward == nil else { return false }
        // The inbox applies the shared mention ID bounds before admitting
        // the card. Direct chats cannot carry group mentions.
        if mentionIDs != nil, !threadID.hasSuffix("@chatroom"), !threadID.hasSuffix("@im.chatroom") { return false }
        switch (attachedContact, attachedLocation) {
        case (let contact?, nil): return body == "联系人名片" && contact.isValid
        case (nil, let location?): return body == "位置" && location.isValid
        default: return false
        }
    }

    var protectedAttachmentBytes: Int {
        nonQuoteAttachmentBytes + (embeddedQuote?.mediaBytes ?? 0)
    }

    var nonQuoteAttachmentBytes: Int {
        [attachedImage?.protectedPacket, attachedFile?.protectedPacket, attachedVideo?.protectedPacket,
         attachedVoice?.protectedPacket, attachedForward?.protectedPacket,
         attachedLink?.channelsPacket, applicationMessage?.expansionPacket].compactMap { $0?.count }.reduce(0, +) + (attachedSticker?.packetBytes ?? 0) + (attachedForward?.shareRecord?.utf8.count ?? 0) + (forwardRich?.evidenceBytes ?? 0)
    }

    var date: Date { Date(timeIntervalSince1970: timestamp) }
    var isLocal: Bool { id.hasPrefix("local-") }
    var key: MessageKey { .init(threadID: threadID, serverOrLocalID: id) }
    var quoteKey: MessageKey? { quoteServerID.map { .init(threadID: threadID, serverOrLocalID: $0) } }
    var serviceKey: MessageKey {
        .init(threadID: threadID, serverOrLocalID: delivery?.serverID ?? id)
    }

    func redacted() -> ChatMessage {
        .init(id: id, threadID: threadID, body: "消息已撤回", outgoing: outgoing,
              timestamp: timestamp, delivery: delivery, localPicture: localPicture)
    }
}

struct ConversationMediaEntry: Equatable {
    enum Kind { case image, video, channels }
    enum Direction: Int { case previous = -1, next = 1 }

    let key: MessageKey
    let kind: Kind

    init?(row: ChatMessage, thread: String, recalled: Set<MessageKey>, allowChannels: Bool) {
        guard row.threadID == thread, !row.isLocal, !recalled.contains(row.serviceKey),
              !recalled.contains(row.key) else { return nil }
        if let picture = row.attachedImage, !picture.variants.isEmpty { kind = .image }
        else if let video = row.attachedVideo, !video.copies.isEmpty { kind = .video }
        else if allowChannels, let card = row.attachedLink, card.kind == .channels,
                card.channelsPacket != nil, card.isValid { kind = .channels }
        else { return nil }
        key = row.key
    }

    static func swipe(horizontal: Double, vertical: Double) -> Direction? {
        guard abs(horizontal) >= 48, abs(horizontal) >= abs(vertical) * 1.5 else { return nil }
        return horizontal < 0 ? .next : .previous
    }
}

/// UI window over the already committed inbox. Paging never fetches messages.
struct ConversationTimeline {
    static let pageSize = 60
    private static let focusContext = 20
    private(set) var firstShown: MessageKey?
    private(set) var initialized = false

    func start(in rows: [ChatMessage]) -> Int {
        firstShown.flatMap { key in rows.firstIndex { $0.key == key } }
            ?? max(0, rows.count - Self.pageSize)
    }

    mutating func open(_ rows: [ChatMessage], focus: MessageKey?) {
        guard !initialized, !rows.isEmpty else { return }
        initialized = true
        firstShown = rows[start(in: rows)].key
        if let focus { include(focus, in: rows) }
    }

    mutating func include(_ key: MessageKey, in rows: [ChatMessage]) {
        guard let index = rows.firstIndex(where: { $0.key == key }), index < start(in: rows) else { return }
        firstShown = rows[max(0, index - Self.focusContext)].key
    }

    /// Preserve the former first row as a positioning anchor when prepending.
    mutating func revealOlder(in rows: [ChatMessage]) -> MessageKey? {
        let start = start(in: rows)
        guard start > 0 else { return nil }
        firstShown = rows[max(0, start - Self.pageSize)].key
        return rows[start].key
    }
}

/// Remember the measured edge both before and after content changes. SwiftUI
/// may report the new layout before its latest-row observer is delivered.
struct ConversationTimelineEdge {
    struct Sample: Equatable, Sendable {
        let latest: MessageKey?
        let near: Bool
    }

    private var previous: Sample?
    private var current: Sample?
    private var holdingForJump = false
    var nearLatest: Bool { !holdingForJump && (current?.near ?? true) }

    mutating func record(_ sample: Sample) {
        if current?.latest != sample.latest { previous = current }
        current = sample
        holdingForJump = false
    }

    mutating func holdForJump() { holdingForJump = true }

    mutating func finishedJump() { holdingForJump = false }

    func shouldFollow(from latest: MessageKey?) -> Bool {
        guard !holdingForJump else { return false }
        if let current, current.latest == latest { return current.near }
        if let previous, previous.latest == latest { return previous.near }
        return current == nil
    }
}

/// Small per-account UI preference, separate from the inbox/outbox and
/// protected by the same file policy. Only committed message IDs are stored.
struct ConversationReadingPositions: Codable, Equatable {
    static let limit = 128
    private let version: Int
    private let account: String
    private(set) var keys: [MessageKey]

    private init(account: String) {
        version = 1
        self.account = account
        keys = []
    }

    static func load(account: String, from disk: any InboxPersistence) throws -> Self {
        guard let data = try disk.load() else { return .init(account: account) }
        guard data.count <= 100 * 1024 else { throw InboxError.invalidSnapshot }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.version == 1, value.account == account, value.keys.count <= Self.limit,
              Set(value.keys.map(\.threadID)).count == value.keys.count,
              value.keys.allSatisfy(Self.valid) else { throw InboxError.invalidSnapshot }
        return value
    }

    static func valid(_ key: MessageKey) -> Bool {
        (1...512).contains(key.threadID.utf8.count) && !key.threadID.utf8.contains(0) &&
            TextDelivery.validServerID(key.serverOrLocalID)
    }

    func anchor(for thread: String, in rows: [ChatMessage], recalled: Set<MessageKey>) -> MessageKey? {
        guard let key = keys.first(where: { $0.threadID == thread }), !recalled.contains(key),
              rows.contains(where: { $0.key == key && !$0.isLocal && !recalled.contains($0.serviceKey) })
        else { return nil }
        return key
    }

    mutating func remember(_ target: MessageKey?, for thread: String) {
        if let target, target.threadID != thread || !Self.valid(target) { return }
        keys.removeAll { $0.threadID == thread }
        if let target { keys.insert(target, at: 0) }
        if keys.count > Self.limit { keys.removeLast(keys.count - Self.limit) }
    }

    func save(to disk: any InboxPersistence) throws {
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= 100 * 1024 else { throw InboxError.overLimit }
        try disk.save(bytes)
    }
}

struct Chat: Identifiable, Hashable, Sendable {
    static let fileTransferID = "filehelper"
    static let fileTransfer = Self(id: fileTransferID, title: "文件传输助手",
                                   symbol: "arrow.left.arrow.right", tint: 0, group: false)

    let id: String
    let title: String
    let symbol: String
    let tint: Int
    let group: Bool

    var isFileTransfer: Bool { id == Self.fileTransferID }
}

enum ConversationCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case direct, group, official, service
    var id: Self { self }

    static func peerFamily(_ id: String) -> UInt8 {
        if let family = id.utf8.withContiguousStorageIfAvailable({
            xm_conversation_peer_family($0.baseAddress, $0.count)
        }) { return family }
        return Array(id.utf8).withUnsafeBufferPointer {
            xm_conversation_peer_family($0.baseAddress, $0.count)
        }
    }

    static func classify(_ id: String, business: ContactProfile.BusinessKind?) -> Self? {
        let family = peerFamily(id)
        if family == 2 { return .group }
        guard family == 3 || family == 4 else { return nil }
        switch business {
        case .official: return .official
        case .service: return .service
        case .other: return nil
        case nil: return family == 4 ? .direct : nil
        }
    }
}

struct ConversationListing {
    let chats: [Chat]
    let latest: [String: ChatMessage]
    let unread: [ConversationCategory: Int]
    let totalUnread: Int
    let unclassifiedCount: Int
    let messageHits: [ConversationSearchHit]
    let messageMatchCount: Int
}

enum InboxSearchScope: String, CaseIterable, Identifiable, Sendable {
    case all, contacts, groups, messages, others
    var id: Self { self }

    func includes(_ scope: Self) -> Bool { self == .all || self == scope }

    static func term(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.utf8.count <= 512 ? value : nil
    }
}

struct InboxSearchRequest: Hashable, Sendable {
    let term: String
    let scope: InboxSearchScope
    let categories: Set<ConversationCategory>
    let messageLimit: Int

    init?(_ input: String, scope: InboxSearchScope, categories: Set<ConversationCategory>, messageLimit: Int) {
        guard let term = InboxSearchScope.term(input) else { return nil }
        self.term = term
        self.scope = scope
        self.categories = categories
        self.messageLimit = max(1, min(messageLimit, InboxSnapshot.maxMessages))
    }
}

struct InboxFriendSearchHit: Identifiable, Sendable {
    let id: String
    let peer: String
    let greeting: String
}

struct InboxSearchResults: Sendable {
    var contacts: [Chat] = []
    var groups: [Chat] = []
    var others: [Chat] = []
    var requests: [InboxFriendSearchHit] = []
    var messages: [ConversationSearchHit] = []
    var messageCount = 0

    var isEmpty: Bool {
        contacts.isEmpty && groups.isEmpty && others.isEmpty && requests.isEmpty && messageCount == 0
    }
}

struct ConversationSearchHit: Identifiable, Sendable {
    let id: MessageKey
    let chat: Chat
    let title: String
    let timestamp: Date
    let snippet: Snippet

    struct Snippet: Equatable, Sendable {
        let before: String
        let match: String
        let after: String

        init(_ text: String, range: Range<String.Index>) {
            let prefix = text[..<range.lowerBound]
            let suffix = text[range.upperBound...]
            let left = prefix.suffix(26)
            let right = suffix.prefix(58)
            func inline(_ part: Substring) -> String {
                part.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            }
            before = (left.startIndex != prefix.startIndex ? "…" : "") + inline(left)
            let word = text[range]
            let head = word.prefix(128)
            match = inline(head)
            after = head.endIndex == word.endIndex
                ? inline(right) + (right.endIndex != suffix.endIndex ? "…" : "")
                : "…"
        }
    }
}

struct DeferredCommand: Codable, Hashable, Sendable {
    let kind: Int32
    let payload: [UInt8]
}

/// The native repair ABI has a small per-call budget. Overflow is retained
/// as compact base64 data in the same protected, atomic inbox checkpoint.
struct ArchivedDeferredCommand: Codable, Hashable {
    let kind: Int32
    let payload: Data

    init(_ command: DeferredCommand) {
        kind = command.kind
        payload = Data(command.payload)
    }

    var unpacked: DeferredCommand { .init(kind: kind, payload: Array(payload)) }
}

private enum DeferredProjectionBudget {
    static let items = 256
    static let bytes = 512 * 1024
    static let archiveItems = 32_768
    static let archiveBytes = 8 * 1024 * 1024

    static func batches(_ commands: [DeferredCommand]) -> [[DeferredCommand]] {
        var pages: [[DeferredCommand]] = []
        var page: [DeferredCommand] = []
        var bytesUsed = 0
        for command in commands where command.payload.count <= bytes {
            if page.count == items || command.payload.count > bytes - bytesUsed {
                pages.append(page)
                page = []
                bytesUsed = 0
            }
            page.append(command)
            bytesUsed += command.payload.count
        }
        if !page.isEmpty { pages.append(page) }
        return pages
    }
}

struct LocalProjectionReview: Equatable, Sendable {
    let account: String
    let cursor: [UInt8]
    let commands: [DeferredCommand]
    var count: Int { commands.count }
}

enum LocalProjectionRepairResult: Equatable {
    case applied(processed: Int, addedMessages: Int, remaining: Int)
    case unchanged(remaining: Int)
    case changed, invalidProjection, storageUnavailable

    var message: String {
        switch self {
        case .applied(let processed, let added, let remaining):
            AppLanguage.text("history.sync.repair.applied", defaultValue: "已处理 \(processed) 条，新增 \(added) 条本机消息；仍有 \(remaining) 条待处理。未推进同步游标。")
        case .unchanged(let remaining):
            AppLanguage.text("history.sync.repair.unchanged", defaultValue: "没有可恢复的变化。\(remaining) 条记录仍保留在本机。")
        case .changed: AppLanguage.text("账号或待处理记录已变化。请重新核对；没有写入。")
        case .invalidProjection: AppLanguage.text("无法安全重解析这些记录，原有记录与游标均未改变。")
        case .storageUnavailable: AppLanguage.text("无法保存修复结果，原同步游标未改变。已识别的撤回内容仍会在本机隐藏。")
        }
    }
}

/// Sanitized Rust output from an authenticated foreground sync. The ID is only
/// a local correlation value; it cannot be used to act on the remote call.
struct ForegroundCallEvent: Decodable, Equatable {
    enum Kind: String, Decodable {
        case voice, video, cancelled, conference
        case conferenceCancelled = "conference_cancelled"
    }

    let id: String
    let expiresAt: UInt64
    let kind: Kind
    let caller: String?
    var canDecline: Bool? = nil
    var canAnswer: Bool? = nil
    var groupId: String? = nil
    var canJoin: Bool? = nil
}

struct ForegroundCallNotices {
    struct Notice: Equatable {
        let id: String
        let caller: String
        let video: Bool
        let canDecline: Bool
        let canAnswer: Bool
        let deadline: ContinuousClock.Instant
    }

    struct Conference: Equatable {
        let id: String
        let caller: String
        let groupID: String
        let canJoin: Bool
        let deadline: ContinuousClock.Instant
    }

    struct Ringtone: Equatable {
        enum Kind: Hashable { case direct, group }
        struct Key: Hashable {
            let kind: Kind
            let id: String
        }

        let key: Key
        let thread: String
        let deadline: ContinuousClock.Instant
    }

    private(set) var active: Notice?
    private(set) var conferences: [Conference] = []
    var conference: Conference? { conferences.first }
    var presentedRingtone: Ringtone? {
        if let active {
            return .init(key: .init(kind: .direct, id: active.id), thread: active.caller, deadline: active.deadline)
        }
        guard let conference else { return nil }
        return .init(key: .init(kind: .group, id: conference.id), thread: conference.groupID, deadline: conference.deadline)
    }
    var nextDeadline: ContinuousClock.Instant? {
        (conferences.map(\.deadline) + [active?.deadline].compactMap { $0 }).min()
    }
    /// Keep dismissed, coalesced and cancelled notices until they cannot
    /// reappear. A late replay must not make a new banner.
    private var consumed: [String: ContinuousClock.Instant] = [:]
    private var consumedConferences: [String: ContinuousClock.Instant] = [:]

    @discardableResult
    mutating func apply(_ events: [ForegroundCallEvent], wall: Date, at now: ContinuousClock.Instant) -> Ringtone? {
        guard let epoch = UInt64(exactly: wall.timeIntervalSince1970.rounded(.down)),
              epoch <= UInt64(UInt32.max) else { return nil }
        let previous = active?.id
        let previousConferences = Set(conferences.map(\.id))
        expire(at: now)
        consumed = consumed.filter { $0.value > now }
        consumedConferences = consumedConferences.filter { $0.value > now }
        for event in events {
            let direct = event.kind != .conference && event.kind != .conferenceCancelled
            guard event.id.utf8.count == 64, event.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  epoch < event.expiresAt, event.expiresAt - epoch <= (direct ? 58 : 35) else { continue }
            let delay = Double(event.expiresAt) - wall.timeIntervalSince1970
            guard delay > 0 else { continue }
            let deadline = now.advanced(by: .seconds(delay))
            if event.kind == .conferenceCancelled {
                guard event.caller == nil, event.groupId == nil else { continue }
                conferences.removeAll { $0.id == event.id }
                if let seen = consumedConferences[event.id] {
                    consumedConferences[event.id] = max(seen, deadline)
                } else if consumedConferences.count < 64 {
                    consumedConferences[event.id] = deadline
                }
                continue
            }
            if event.kind == .conference {
                guard let group = event.groupId, group.hasSuffix("@chatroom"),
                      group.utf8.count <= 128, GroupCreationDraft.validRoom(group),
                      let caller = event.caller, ContactRemarkSnapshot.validPeer(caller),
                      consumedConferences[event.id] == nil, consumedConferences.count < 64 else { continue }
                consumedConferences[event.id] = deadline
                if conferences.count < 8 {
                    conferences.append(.init(id: event.id, caller: caller, groupID: group,
                                             canJoin: event.canJoin == true, deadline: deadline))
                }
                continue
            }
            guard event.groupId == nil else { continue }
            let retainUntil = deadline.advanced(by: .seconds(10))
            if event.kind == .cancelled {
                guard event.caller == nil else { continue }
                if active?.id == event.id { active = nil }
                if let seen = consumed[event.id] {
                    consumed[event.id] = max(seen, retainUntil)
                } else if consumed.count < 64 {
                    consumed[event.id] = retainUntil
                }
                continue
            }
            guard let caller = event.caller, (1...128).contains(caller.utf8.count),
                  !caller.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  consumed[event.id] == nil, consumed.count < 64 else { continue }
            consumed[event.id] = retainUntil
            if active == nil {
                active = .init(id: event.id, caller: caller, video: event.kind == .video,
                               canDecline: event.canDecline == true,
                               canAnswer: event.canAnswer ?? (event.kind == .voice && event.canDecline == true),
                               deadline: deadline)
            }
        }
        // Resolve the entire batch first, including cancellation. Sound only
        // the new banner that actually won presentation, not a hidden queue.
        guard let ringtone = presentedRingtone else { return nil }
        switch ringtone.key.kind {
        case .direct: return ringtone.key.id != previous ? ringtone : nil
        case .group: return previousConferences.contains(ringtone.key.id) ? nil : ringtone
        }
    }

    mutating func hide(id: String) {
        if active?.id == id { active = nil }
    }

    mutating func hideConference(id: String) {
        conferences.removeAll { $0.id == id }
    }

    mutating func expire(at now: ContinuousClock.Instant) {
        if let active, active.deadline <= now { self.active = nil }
        conferences.removeAll { $0.deadline <= now }
    }
}

enum CallDeclineOutcome: String, Decodable {
    case declined, ended, unconfirmed
    case notSubmitted = "not_submitted"

    var title: String {
        switch self {
        case .declined: AppLanguage.text("微信已确认拒接。")
        case .ended: AppLanguage.text("这通邀请已结束。")
        case .notSubmitted: AppLanguage.text("未向微信提交拒接。")
        case .unconfirmed: AppLanguage.text("拒接结果未确认，不会自动重试。")
        }
    }
}

struct CallDeclineReceipt: Decodable {
    let account: String
    let id: String
    let caller: String
    let outcome: CallDeclineOutcome
    var video: Bool? = nil
}

struct CallTerminalReceipt: Codable, Equatable {
    enum Action: String, Codable { case end, cancel, exit, reject }
    enum Evidence: String, Codable {
        case requested, unconfirmed, confirmed
        case notSubmitted = "not_submitted"
    }

    let action: Action
    let evidence: Evidence

    static let endRequested = Self(action: .end, evidence: .requested)

    var valid: Bool {
        action != .end || evidence == .requested
    }

    var title: String? {
        switch (action, evidence) {
        case (.cancel, .confirmed): AppLanguage.text("微信已确认取消呼叫。")
        case (.exit, .confirmed): AppLanguage.text("微信已确认退出通话。")
        case (.reject, .confirmed): AppLanguage.text("微信已确认拒接。")
        case (.cancel, .notSubmitted): AppLanguage.text("未向微信提交取消呼叫。")
        case (.exit, .notSubmitted): AppLanguage.text("未向微信提交退出通话。")
        case (.reject, .notSubmitted): AppLanguage.text("未向微信提交拒接。")
        case (.cancel, .unconfirmed): AppLanguage.text("取消呼叫的结果未确认，不会自动重试。")
        case (.exit, .unconfirmed): AppLanguage.text("退出通话的结果未确认，不会自动重试。")
        case (.reject, .unconfirmed): AppLanguage.text("拒接结果未确认，不会自动重试。")
        default: nil
        }
    }
}

struct VoiceCallReceipt: Decodable {
    enum Phase: String, Decodable {
        case connecting, ringing, ready, ending, ended, unconfirmed
        case notSubmitted = "not_submitted"
        case relayUnavailable = "relay_unavailable"
        case peerBusy = "peer_busy"
        case peerDeclined = "peer_declined"
        case noAnswer = "no_answer"

        var terminal: Bool {
            switch self {
            case .connecting, .ringing, .ready, .ending: false
            default: true
            }
        }

        var title: String {
            switch self {
            case .connecting: AppLanguage.text("正在连接语音…")
            case .ringing: AppLanguage.text("等待对方接听…")
            case .ready: AppLanguage.text("语音已连接")
            case .ending: AppLanguage.text("正在结束…")
            case .ended: AppLanguage.text("通话已结束。")
            case .notSubmitted: AppLanguage.text("未向微信提交本次通话请求。")
            case .relayUnavailable: AppLanguage.text("语音连接失败，通话已结束。")
            case .peerBusy: AppLanguage.text("对方正忙。")
            case .peerDeclined: AppLanguage.text("对方已拒接。")
            case .noAnswer: AppLanguage.text("对方未接听。")
            case .unconfirmed: AppLanguage.text("通话结果未确认，不会自动重试。")
            }
        }
    }
    let id: String
    let phase: Phase
    var diagnostic: String? = nil
    var invitationSummary: GroupVoiceInvitationSummary? = nil
    var inviteResult: GroupVoiceInviteResult? = nil
    var roster: CallRosterSnapshot? = nil
    var terminalReceipt: CallTerminalReceipt? = nil
    var peerOutcome: Phase? = nil
}

struct CallRosterSnapshot: Decodable, Equatable {
    enum PeerProgress: String, Decodable {
        case invited, acknowledged, joined

        var title: String {
            switch self {
            case .invited: AppLanguage.text("邀请已发出，等待对方设备确认…")
            case .acknowledged: AppLanguage.text("对方设备已收到邀请，等待接听…")
            case .joined: AppLanguage.text("对方已加入，正在连接音视频…")
            }
        }
    }

    struct Member: Decodable, Equatable, Identifiable {
        enum Membership: String, Decodable { case joined, invited }
        let memberId: UInt16
        let contactId: String
        let membership: Membership
        let microphoneEnabled: Bool?
        let cameraEnabled: Bool?
        var id: String { contactId }
    }

    let groupMembers: [Member]?
    let peerMicrophoneMuted: Bool?
    let peerCameraEnabled: Bool?
    let peerProgress: PeerProgress?
}

struct GroupVoiceInvitationSummary: Decodable {
    let submitted: Int
    let rejected: Int
    let unknown: Int
    let verificationRequired: Bool

    var text: String {
        if verificationRequired { return AppLanguage.text("微信要求验证，本机不会自动重试。") }
        var parts = [AppLanguage.text("call.invite.submitted", defaultValue: "已受理 \(submitted)")]
        if rejected > 0 { parts.append(AppLanguage.text("call.invite.rejected", defaultValue: "未受理 \(rejected)")) }
        if unknown > 0 { parts.append(AppLanguage.text("call.invite.unknown", defaultValue: "未确认 \(unknown)")) }
        return parts.joined(separator: " · ")
    }
}

struct GroupVoiceInviteResult: Decodable {
    enum Status: String, Decodable {
        case reported, unconfirmed
        case notSubmitted = "not_submitted"
    }
    let id: String
    let status: Status
    let summary: GroupVoiceInvitationSummary?
}

struct VoiceCallDisplay {
    let id: String
    let name: String
    var outgoing = false
    var video = false
    var directPeer: String? = nil
    var conferenceGroup: String? = nil
    var conference: Bool { conferenceGroup != nil }
    var phase: VoiceCallReceipt.Phase = .connecting
    var endRequested = false
    var terminalReceipt: CallTerminalReceipt?
    var statusTitle: String {
        if phase == .ready && muted { return AppLanguage.text("已连接 · 麦克风静音") }
        if conference && phase == .ringing { return AppLanguage.text("等待群成员加入…") }
        if !conference, phase == .connecting || phase == .ringing, let progress = roster?.peerProgress {
            return progress.title
        }
        return phase.title
    }
    var muted = true
    var playbackMuted = false
    var roster: CallRosterSnapshot? = nil
    var invitationSummary: GroupVoiceInvitationSummary?
    var invitedMembers: Set<String> = []
    var pendingInvite: String?
    var pendingInviteDeadline: ContinuousClock.Instant?
    var invitationsHeld = false
}

struct GroupVoiceSelection: Equatable {
    let generation: UUID
    let account: String
    let group: String
    let name: String
    let members: [GroupMember]
    var callID: String? = nil

    static let limit = 100

    static func candidates(in roster: GroupRoster?, group: String, account: String) -> [GroupMember] {
        guard let roster, roster.room == group, roster.complete,
              roster.members.contains(where: { $0.id == account }) else { return [] }
        return roster.members.filter {
            $0.id.utf8.count <= 128 && GroupCreationDraft.validMember($0.id, own: account)
        }
    }

    static func selected(_ ids: Set<String>, from candidates: [GroupMember]) -> [GroupMember]? {
        guard (1...limit).contains(ids.count), Set(ids.map { $0.lowercased() }).count == ids.count else { return nil }
        let members = candidates.filter { ids.contains($0.id) }.sorted { $0.id < $1.id }
        return members.count == ids.count ? members : nil
    }
}

struct VoiceDialSelection: Equatable {
    let generation: UUID
    let account: String
    let peer: String
    let name: String

    static func operationID() -> String {
        let input = Data(("XiaoeMei/call-dial/v1/" + UUID().uuidString).utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }
}

/// A private no-retry fence, not a call history. No call secrets or request data
/// are written. The incoming ID or the outgoing operation ID survives reconnect.
struct CallDeclineJournal {
    enum Result: String, Codable { case pending, unconfirmed, settled, notSubmitted }

    private struct Stored: Codable {
        var version = 1
        let account: String
        var consumed: [String: UInt64] = [:]
        var outcomes: [String: Result]? // absent in older journals
        var terminal: [String: CallTerminalReceipt]?
    }

    private struct Row: Codable {
        let expires: UInt64
        let outcome: Result?
        let terminal: CallTerminalReceipt?
    }

    let account: String
    let disk: any InboxPersistence
    let database: SQLiteInbox?

    init(account: String, disk: any InboxPersistence, database: SQLiteInbox? = nil) {
        self.account = account
        self.disk = disk
        self.database = database
    }

    private func readLegacy() throws -> Stored {
        guard let data = try disk.load() else { return Stored(account: account) }
        guard data.count <= 96 * 1024 else { throw InboxError.invalidSnapshot }
        return try JSONDecoder().decode(Stored.self, from: data)
    }

    private func validate(_ stored: Stored) throws {
        guard stored.version == 1, stored.account == account, stored.consumed.count <= 256,
              stored.consumed.allSatisfy({ Self.valid($0.key) && (1...(UInt64(UInt32.max) + 4200)).contains($0.value) }),
              stored.outcomes?.keys.allSatisfy({ stored.consumed[$0] != nil }) ?? true,
              stored.terminal?.allSatisfy({ stored.outcomes?[$0.key] != nil && $0.value.valid }) ?? true
        else { throw InboxError.invalidSnapshot }
    }

    private func sqlRows(_ stored: Stored) throws -> [SQLiteInbox.LocalRecord] {
        try stored.consumed.sorted(by: { $0.key < $1.key }).map { id, expiry in
            try .init(key: id, record: Row(expires: expiry, outcome: stored.outcomes?[id], terminal: stored.terminal?[id]))
        }
    }

    private func load(now: UInt64) throws -> (state: Stored, rows: [SQLiteInbox.LocalRecord]) {
        guard now > 0, now <= UInt64(UInt32.max) else { throw InboxError.invalidPayload }
        var stored = Stored(account: account)
        var rows: [SQLiteInbox.LocalRecord] = []
        if let database {
            var saved = try database.localRecords(account, .callActions)
            if saved == nil {
                let legacy = try readLegacy()
                try validate(legacy)
                try database.importLocalRecords(account, .callActions, rows: sqlRows(legacy))
                saved = try database.localRecords(account, .callActions)
            }
            guard let saved, saved.count <= 256 else { throw InboxError.invalidSnapshot }
            rows = saved
            let decoder = JSONDecoder()
            for entry in rows {
                let row = try decoder.decode(Row.self, from: entry.value)
                stored.consumed[entry.key] = row.expires
                if let outcome = row.outcome {
                    if stored.outcomes == nil { stored.outcomes = [:] }
                    stored.outcomes?[entry.key] = outcome
                }
                if let terminal = row.terminal {
                    if stored.terminal == nil { stored.terminal = [:] }
                    stored.terminal?[entry.key] = terminal
                }
            }
        } else {
            stored = try readLegacy()
        }
        try validate(stored)
        stored.consumed = stored.consumed.filter { $0.value > now }
        stored.outcomes = stored.outcomes?.filter { stored.consumed[$0.key] != nil }
        stored.terminal = stored.terminal?.filter { stored.consumed[$0.key] != nil }
        return (stored, rows)
    }

    private func save(_ stored: Stored, from rows: [SQLiteInbox.LocalRecord]) throws {
        if let database {
            // Commit the reservation before a call action can reach the bridge.
            // Compare the original rows in the write transaction; never grant
            // admission if another writer changed the persisted fence.
            try database.changeLocalRecords(account, .callActions, from: rows, to: sqlRows(stored))
        } else {
            try disk.save(JSONEncoder().encode(stored))
        }
    }

    func reserve(_ id: String, now: UInt64, trackOutcome: Bool = false) throws -> Bool {
        guard Self.valid(id) else { throw InboxError.invalidPayload }
        let (current, rows) = try load(now: now)
        var stored = current
        guard stored.consumed[id] == nil, stored.consumed.count < 256 else { return false }
        // Keep the fence across interruption for the full maximum call duration.
        stored.consumed[id] = now + (trackOutcome ? 4200 : 300)
        if trackOutcome {
            stored.outcomes = stored.outcomes ?? [:]
            stored.outcomes?[id] = .pending
        }
        try save(stored, from: rows)
        return true
    }

    func record(_ result: Result, for id: String, now: UInt64) throws {
        guard Self.valid(id), result != .pending else { throw InboxError.invalidPayload }
        let (current, rows) = try load(now: now)
        var stored = current
        guard let prior = stored.outcomes?[id], prior == .pending || prior == .unconfirmed else { return }
        stored.outcomes?[id] = result
        if result == .settled || result == .notSubmitted { stored.consumed[id] = now + 300 }
        try save(stored, from: rows)
    }

    func recordTerminal(_ receipt: CallTerminalReceipt, for id: String, now: UInt64) throws {
        guard Self.valid(id), receipt.valid else { throw InboxError.invalidPayload }
        let (current, rows) = try load(now: now)
        var stored = current
        guard stored.outcomes?[id] != nil else { return }
        if let prior = stored.terminal?[id] {
            guard prior != receipt, prior.evidence != .confirmed, prior.evidence != .notSubmitted,
                  receipt.evidence != .requested,
                  prior.evidence != .unconfirmed || receipt.evidence == .confirmed,
                  prior.evidence == .requested || prior.action == receipt.action
            else { return }
        }
        stored.terminal = stored.terminal ?? [:]
        stored.terminal?[id] = receipt
        try save(stored, from: rows)
    }

    func terminalReceipt(for id: String, now: UInt64) throws -> CallTerminalReceipt? {
        guard Self.valid(id) else { throw InboxError.invalidPayload }
        return try load(now: now).state.terminal?[id]
    }

    func interruptedTerminal(now: UInt64) throws -> CallTerminalReceipt? {
        let stored = try load(now: now).state
        return stored.terminal?.filter { entry in
            stored.outcomes?[entry.key] == .pending || stored.outcomes?[entry.key] == .unconfirmed
        }.max(by: { (stored.consumed[$0.key] ?? 0) < (stored.consumed[$1.key] ?? 0) })?.value
    }

    func hasUnconfirmed(now: UInt64) throws -> Bool {
        try load(now: now).state.outcomes?.values.contains { $0 == .unconfirmed || $0 == .pending } ?? false
    }

    static func valid(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct SyncPage: Decodable {
    let cursor: [UInt8]
    let hasMore: Bool
    let messages: [ChatMessage]
    let deferred: [DeferredCommand]
    var recalls: [MessageKey]? = nil
    var quoteBlockedThreads: Set<String>? = nil
    var friendRequests: [IncomingFriendEvent]? = nil
    var contactRemovals: Set<String>? = nil
    var readCutoffs: [String: UInt32]? = nil
    var callEvents: [ForegroundCallEvent]? = nil
    var rosterVersions: [String: UInt32]? = nil
    var announcementVersions: [String: UInt32]? = nil
    var stickerLibraryChanged: Bool? = nil
    var paymentUpdates: [PaymentUpdate]? = nil
}

/// Coarse local diagnostics only: no account identifiers, cursor, or content.
enum InboxReceiveCode: String, Error {
    case saved = "SYNC-SAVED"
    case empty = "SYNC-EMPTY"
    case replay = "SYNC-REPLAY"
    case more = "SYNC-MORE"
    case transport = "SYNC-NET"
    case service = "SYNC-SERVICE"
    case page = "SYNC-PAGE"
    case cursor = "SYNC-CURSOR"
    case concurrent = "SYNC-CONCURRENT"
    case localData = "SYNC-LOCAL-DATA"
    case storage = "SYNC-STORAGE"
    case busy = "SYNC-BUSY"
}

/// Packet sources are responsible for authentication. The offline source never
/// opens a socket; a future live source must hand over only validated responses.
protocol SyncPacketSource {
    var account: String { get }
    func packet(since cursor: [UInt8]) throws -> Data
}

struct FixturePacketSource: SyncPacketSource {
    let account = "demo_self"

    func packet(since cursor: [UInt8]) throws -> Data {
        try cursor.withUnsafeBufferPointer { prior in
            try RustSync.result(maximum: 256 * 1024) { output, size in
                xm_fixture_sync_packet(prior.baseAddress, prior.count, output, size)
            }
        }
    }
}

enum RustSync {
    static func decode(_ packet: Data, cursor: [UInt8], account: String) throws -> SyncPage {
        let account = Array(account.utf8)
        let json = try packet.withUnsafeBytes { input in
            try cursor.withUnsafeBufferPointer { prior in
                try account.withUnsafeBufferPointer { name in
                    try result(maximum: 2 * 1024 * 1024) { output, size in
                        xm_decode_sync_json(
                            input.bindMemory(to: UInt8.self).baseAddress, input.count,
                            prior.baseAddress, prior.count, name.baseAddress, name.count,
                            output, size
                        )
                    }
                }
            }
        }
        return try JSONDecoder().decode(SyncPage.self, from: json)
    }

    static func reproject(_ commands: [DeferredCommand], account: String) throws -> SyncPage {
        try JSONDecoder().decode(SyncPage.self, from: reprojectData(commands, account: account))
    }

    static func reprojectData(_ commands: [DeferredCommand], account: String) throws -> Data {
        let encoded = try JSONEncoder().encode(commands)
        let account = Array(account.utf8)
        return try encoded.withUnsafeBytes { input in
            try account.withUnsafeBufferPointer { name in
                try result(maximum: 3 * 1024 * 1024) { output, size in
                    xm_reproject_deferred(
                        input.bindMemory(to: UInt8.self).baseAddress, input.count,
                        name.baseAddress, name.count, output, size
                    )
                }
            }
        }
    }

    static func result(maximum: Int, copy: (UnsafeMutablePointer<UInt8>?, Int) -> Int) throws -> Data {
        let required = copy(nil, 0)
        guard required > 0, required <= maximum else { throw InboxError.invalidPayload }
        var data = Data(count: required)
        let written = data.withUnsafeMutableBytes { output in
            copy(output.bindMemory(to: UInt8.self).baseAddress, output.count)
        }
        guard written == required else { throw InboxError.invalidPayload }
        return data
    }
}

/// Stored as one atomic app-owned checkpoint: no cursor can outlive its rows.
/// Only user-edited composer text and recipient-scoped references are kept.
/// Drafts are preferences, never send intents.
struct ConversationComposerDraft: Codable, Equatable {
    let text: String
    let quote: MessageKey?
    let mentions: [String]
    let mentionEveryone: Bool

    var isEmpty: Bool { text.isEmpty && quote == nil && mentions.isEmpty && !mentionEveryone }

    func valid(for thread: String) -> Bool {
        guard DirectoryCache.validID(thread), !isEmpty, text.utf8.count <= 4096, !text.utf8.contains(0),
              mentions.count <= 128, Set(mentions).count == mentions.count, mentions.allSatisfy(MentionScope.validID)
        else { return false }
        if let quote, quote.threadID != thread || !TextDelivery.validServerID(quote.serverOrLocalID) { return false }
        if !mentions.isEmpty || mentionEveryone {
            guard GroupCreationDraft.validRoom(thread), !mentionEveryone || mentions.isEmpty else { return false }
        }
        return true
    }
}

struct SavedComposerDraft: Codable, Equatable {
    let revision: UUID
    let input: ConversationComposerDraft
}

enum ComposerDraftWrite {
    case saved(SavedComposerDraft?)
    case stale
    case unavailable
}

enum ComposerDraftConsumption {
    case unchanged
    case editor(expectedRevision: UUID?)
}

/// A resumable live sync records only cursor fingerprints, not extra history.
/// Keeping recent cursors across bursts also rejects short server-side loops.
struct InboxSyncContinuation: Codable, Equatable {
    static let pagesPerBurst = 8
    private static let retained = 32
    private(set) var recent: [Data] = []

    private static func fingerprint(_ cursor: [UInt8]) -> Data { Data(SHA256.hash(data: Data(cursor))) }

    mutating func advance(to cursor: [UInt8]) -> Bool {
        let key = Self.fingerprint(cursor)
        guard !cursor.isEmpty, !recent.contains(key) else { return false }
        recent.append(key)
        if recent.count > Self.retained { recent.removeFirst(recent.count - Self.retained) }
        return true
    }

    func isValid(for cursor: [UInt8]) -> Bool {
        !cursor.isEmpty && (1...Self.retained).contains(recent.count) &&
            recent.allSatisfy { $0.count == 32 } && Set(recent).count == recent.count &&
            recent.last == Self.fingerprint(cursor)
    }
}

/// An existing SQLite checkpoint can expose its state without decoding history.
/// A legacy operation that needs every row may materialize this immutable generation.
@propertyWrapper
struct InboxMessageRows: Codable, Equatable {
    final class Backing: @unchecked Sendable {
        private let lock = NSLock()
        private let read: () throws -> [ChatMessage]
        private var cached: [ChatMessage]?
        init(read: @escaping () throws -> [ChatMessage]) { self.read = read }
        func load() throws -> [ChatMessage] {
            try lock.withLock {
                if let cached { return cached }
                let value = try read()
                cached = value
                return value
            }
        }
        var wasRead: Bool { lock.withLock { cached != nil } }
    }

    private var rows: [ChatMessage]
    private var backing: Backing?
    var wrappedValue: [ChatMessage] {
        get { (try? checked()) ?? [] }
        set { rows = newValue; backing = nil }
        _modify {
            if backing != nil {
                rows = (try? checked()) ?? []
                backing = nil
            }
            yield &rows
        }
    }
    init(wrappedValue: [ChatMessage]) { rows = wrappedValue }
    init(deferred: @escaping () throws -> [ChatMessage]) { rows = []; backing = .init(read: deferred) }
    init(from decoder: Decoder) throws { rows = try decoder.singleValueContainer().decode([ChatMessage].self) }
    func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(checked()) }
    func checked() throws -> [ChatMessage] { if let backing { return try backing.load() }; return rows }
    var isDeferred: Bool { backing != nil }
    var wasRead: Bool { backing?.wasRead ?? true }
    func shares(_ other: Self) -> Bool {
        if let backing { return backing === other.backing }
        return other.backing == nil && LocalMentionIndex.sharesRows(rows, other.rows)
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.shares(rhs) { return true }
        guard let before = try? lhs.checked(), let after = try? rhs.checked() else { return false }
        return before == after
    }
}

struct InboxSnapshot: Codable, Equatable {
    var version = 1
    let account: String
    var cursor: [UInt8] = []
    var syncContinuation: InboxSyncContinuation?
    @InboxMessageRows var messages: [ChatMessage] = []

    mutating func deferMessages(_ load: @escaping () throws -> [ChatMessage]) {
        _messages = .init(deferred: load)
    }
    var hasDeferredMessages: Bool { _messages.isDeferred }
    var didReadDeferredMessages: Bool { _messages.wasRead }
    func sharesMessages(with other: Self) -> Bool { _messages.shares(other._messages) }
    func checkedMessages() throws -> [ChatMessage] { try _messages.checked() }
    func metadata() -> Self { var value = self; value.messages = []; return value }
    var deferred: [DeferredCommand] = []
    var deferredOverflow: [ArchivedDeferredCommand]?
    var unread: [String: Int] = [:]
    var unreadMessageKeys: Set<MessageKey>?
    var readCutoffs: [String: UInt32]?
    var readAttempts: [String: ConversationReadAttempt]?
    // Bounded correlation for updates arriving before their message rows.
    // Contains only derived keys and fixed status codes, never payment links.
    var paymentObservations: [String: PaymentUpdate]?
    var pinned: Set<String> = []
    var recalled: Set<MessageKey>?
    var replacedUploadNotices: [String: ReplacedUploadNotice]?
    // nil is disabled; an empty log is an explicitly enabled account.
    var localRecallHistory: LocalRecallSnapshotLog?
    var recallAttempts: [RecallAttempt]?
    var friendRequests: [IncomingFriendEvent]?
    var friendAcceptances: [FriendAcceptanceRecord]?
    var deletedFriendRequestIdentities: Set<String>?
    var remarkAttempts: [ContactRemarkAttempt]?
    var privacyAttempts: [ContactPrivacyAttempt]?
    var contactRemovalAttempts: [ContactRemovalAttempt]?
    var reviewedContactRemovals: [ReviewedContactRemovalReceipt]?
    var reviewedCallKeys: Set<String>?
    var pendingGroupCreations: [GroupCreationAttempt]?
    var reviewedGroupCreations: [ReviewedGroupCreation]?
    var groupEditAttempts: [GroupEditAttempt]?
    var threadPreferences: [String: ThreadPreferences]?
    var threadPreferenceAttempts: [ThreadPreferenceAttempt]?
    var quoteBlockedThreads: Set<String>?
    var directory: DirectoryCache?
    var contactChanges: ContactChangeCheckpoint?
    struct PrivateEraseFence: Codable, Equatable {
        var through: TimeInterval
        var ids: Set<UUID>
    }
    // Only a cutoff and random envelope IDs, never keys or message payloads.
    var privateEraseFences: [String: PrivateEraseFence]?

    func erasedPrivateFile(_ row: ChatMessage) -> Bool {
        guard let fence = privateEraseFences?[row.threadID],
              let name = row.attachedFile?.name, let id = PrivateMessageCodec.id(for: name) else { return false }
        return row.timestamp <= fence.through || fence.ids.contains(id)
    }

    var mediaDownloadPolicy: MediaDownloadPolicy?
    var syncJournal: LocalSyncJournal?
    var stickerRefreshRevision: UUID?
    var keywordForwardRule: KeywordForwardRule?
    var keywordWebhookReceipts: [KeywordWebhookReceipt]?
    var foregroundChatAlerts: Bool?
    var foregroundChatSound: Bool?
    var homeUnreadBadge: Bool?
    var foregroundCallSound: Bool?
    var foregroundRestoreBinding: String?
    var unmutedObservedAt: [String: Date]?
    var composerDrafts: [String: SavedComposerDraft]?
    var deletedConversations: Set<String>?

    static let maxComposerDrafts = 48
    static let maxDeletedFriendRequestIdentities = 8192
    static let maxMessages = 24_000
    static let maxAttachmentEvidenceBytes = 8 * 1024 * 1024
    static let maxEmbeddedQuoteBytes = 2 * 1024 * 1024

    mutating func recordNotificationPreference(_ read: ThreadPreferences, at now: Date = .now) {
        if read.muted == false {
            if unmutedObservedAt == nil { unmutedObservedAt = [:] }
            unmutedObservedAt?[read.thread] = now
        } else {
            unmutedObservedAt?.removeValue(forKey: read.thread)
        }
    }

    mutating func recordSyncActivity(_ changes: [LocalSyncEvent.Change]) {
        guard !changes.isEmpty else { return }
        var journal = syncJournal ?? .init()
        journal.append(changes)
        syncJournal = journal
    }

    var deferredCount: Int { deferred.count + (deferredOverflow?.count ?? 0) }

    mutating func retainDeferred(_ commands: [DeferredCommand]) throws {
        guard !commands.isEmpty else { return }
        var active = Set(deferred)
        var activeBytes = deferred.reduce(0) { $0 + $1.payload.count }
        var archive = deferredOverflow ?? []
        var indexed = Set(archive)
        var archivedBytes = archive.reduce(0) { $0 + $1.payload.count }
        for command in commands where !active.contains(command) {
            let saved = ArchivedDeferredCommand(command)
            guard !indexed.contains(saved) else { continue }
            if deferred.count < DeferredProjectionBudget.items &&
                command.payload.count <= DeferredProjectionBudget.bytes - activeBytes {
                active.insert(command)
                activeBytes += command.payload.count
                deferred.append(command)
            } else {
                // A single deferred command larger than the entire overflow budget
                // cannot be reprojected later; drop it instead of wedging sync.
                guard saved.payload.count <= DeferredProjectionBudget.archiveBytes else { continue }
                while archive.count >= DeferredProjectionBudget.archiveItems ||
                        saved.payload.count > DeferredProjectionBudget.archiveBytes - archivedBytes {
                    // Evict oldest non-message (kind != 5) deferred records first
                    // since local projection repair only reprojects kind == 5.
                    let victimIndex = archive.firstIndex(where: { $0.kind != 5 }) ?? 0
                    let evicted = archive.remove(at: victimIndex)
                    indexed.remove(evicted)
                    archivedBytes -= evicted.payload.count
                }
                indexed.insert(saved)
                archivedBytes += saved.payload.count
                archive.append(saved)
            }
        }
        deferredOverflow = archive.isEmpty ? nil : archive
    }

    func deferredMessageCommands(includeArchive: Bool) -> [DeferredCommand] {
        let active = deferred.filter { $0.kind == 5 }
        guard includeArchive, let deferredOverflow else { return active }
        return active + deferredOverflow.lazy.filter {
            $0.kind == 5 && $0.payload.count <= DeferredProjectionBudget.bytes
        }.map(\.unpacked)
    }

    mutating func removeProjectedDeferred(_ commands: Set<DeferredCommand>) {
        guard !commands.isEmpty else { return }
        deferred.removeAll(where: commands.contains)
        let packed = Set(commands.map(ArchivedDeferredCommand.init))
        deferredOverflow?.removeAll(where: packed.contains)
        if deferredOverflow?.isEmpty == true { deferredOverflow = nil }
    }

    func validate(for account: String, sqlite: Bool = false, partialRows: Bool = false) throws {
        guard syncContinuation?.isValid(for: cursor) ?? true,
              contactChanges?.valid(own: account) ?? true,
              mediaDownloadPolicy?.isValid ?? true,
              keywordForwardRule?.valid(account: account) ?? true,
              syncJournal?.isValid ?? true,
              localRecallHistory?.validates(recalled: recalled ?? []) ?? true,
              foregroundRestoreBinding.map(AttachedFile.validDigest) ?? true else { throw InboxError.invalidSnapshot }
        if let observations = paymentObservations {
            guard observations.count <= 512, observations.allSatisfy({
                $0.key == $0.value.indexKey && $0.value.isValid(for: account)
            }) else { throw InboxError.invalidSnapshot }
        }
        guard messages.allSatisfy({ row in
            row.applicationMessage?.paymentState.map { $0.thread == row.threadID && $0.isValid(for: account) } ?? true
        }) else { throw InboxError.invalidSnapshot }
        if let drafts = composerDrafts {
            guard drafts.count <= Self.maxComposerDrafts,
                  Set(drafts.values.map(\.revision)).count == drafts.count,
                  drafts.allSatisfy({ $0.value.input.valid(for: $0.key) }),
                  drafts.values.reduce(0, { total, draft in
                      total + draft.input.text.utf8.count + draft.input.mentions.reduce(0) { $0 + $1.utf8.count }
                  }) <= 256 * 1024 else { throw InboxError.invalidSnapshot }
        }
        if let hooks = keywordWebhookReceipts {
            var seen: [MessageKey: Set<String>] = [:]
            guard hooks.count <= 200, Set(hooks.map(\.id)).count == hooks.count,
                  hooks.allSatisfy({ $0.valid(account: account) && seen[$0.source, default: []].insert($0.url).inserted })
            else { throw InboxError.invalidSnapshot }
        }
        let cutoffs = readCutoffs ?? [:]
        let reads = readAttempts ?? [:]
        guard cutoffs.count <= 8_000,
              cutoffs.allSatisfy({ ConversationReadBoundary.validThread($0.key) && $0.key != account && $0.value > 0 }),
              reads.count <= 8_000,
              reads.allSatisfy({ $0.key == $0.value.boundary.thread && $0.value.isValid(own: account) }),
              Set(reads.values.map(\.operation)).count == reads.count
        else { throw InboxError.invalidSnapshot }
        if let unreadMessageKeys {
            let incoming = Set(messages.lazy.filter { !$0.outgoing && !$0.isLocal }.map(\.key))
            let keysToCheck = partialRows ? unreadMessageKeys.intersection(messages.lazy.map(\.key)) : unreadMessageKeys
            guard keysToCheck.isSubset(of: incoming),
                  Dictionary(grouping: unreadMessageKeys, by: \.threadID).mapValues(\.count) == unread
            else { throw InboxError.invalidSnapshot }
        }
        let events = friendRequests ?? []
        let acceptances = friendAcceptances ?? []
        if let deletedFriendRequestIdentities, !deletedFriendRequestIdentities.isEmpty {
            guard deletedFriendRequestIdentities.count <= Self.maxDeletedFriendRequestIdentities,
                  deletedFriendRequestIdentities.allSatisfy(IncomingFriendEvent.validFingerprint),
                  !events.contains(where: { $0.replayIdentity.map(deletedFriendRequestIdentities.contains) == true })
            else { throw InboxError.invalidSnapshot }
        }
        let peers = acceptances.compactMap(\.peerKey)
        let remarks = remarkAttempts ?? []
        let privacy = privacyAttempts ?? []
        let removals = contactRemovalAttempts ?? []
        let reviewedRemovals = reviewedContactRemovals ?? []
        guard reviewedRemovals.count <= 512,
              reviewedRemovals.allSatisfy({ $0.isValid && $0.peer != account }),
              Set(reviewedRemovals.map(\.operation)).count == reviewedRemovals.count
        else { throw InboxError.invalidSnapshot }
        if let reviewedCallKeys {
            guard reviewedCallKeys.count <= 512, reviewedCallKeys.allSatisfy(CallDeclineJournal.valid)
            else { throw InboxError.invalidSnapshot }
        }
        let preferenceAttempts = threadPreferenceAttempts ?? []
        let knownPreferences = threadPreferences ?? [:]
        guard preferenceAttempts.count <= 128, preferenceAttempts.allSatisfy({ $0.valid(own: account) }),
              Set(preferenceAttempts.map(\.thread)).count == preferenceAttempts.count,
              Set(preferenceAttempts.map(\.operation)).count == preferenceAttempts.count,
              knownPreferences.count <= 10_000, knownPreferences.allSatisfy({ $0.value.valid(for: $0.key, own: account) })
        else { throw InboxError.invalidSnapshot }
        guard unmutedObservedAt?.allSatisfy({ peer, time in
            knownPreferences[peer]?.muted == false && time.timeIntervalSinceReferenceDate.isFinite
        }) ?? true else { throw InboxError.invalidSnapshot }
        let groupEdits = groupEditAttempts ?? []
        guard groupEdits.count <= 128, groupEdits.allSatisfy({ $0.isValid(own: account) }),
              Set(groupEdits.map(\.operation)).count == groupEdits.count,
              Set(groupEdits.map(\.change.room)).count == groupEdits.count
        else { throw InboxError.invalidSnapshot }
        let creations = pendingGroupCreations ?? []
        guard creations.count <= 128,
              creations.allSatisfy({ $0.draft.isValid(own: account) && TextDelivery.protocolID(for: $0.operation) != 0 }),
              Set(creations.map(\.operation)).count == creations.count,
              Set(creations.map(\.draft.memberKey)).count == creations.count
        else { throw InboxError.invalidSnapshot }
        let reviewedCreations = reviewedGroupCreations ?? []
        let pendingCreations = Dictionary(uniqueKeysWithValues: creations.map { ($0.operation, $0.draft) })
        guard reviewedCreations.count <= 512,
              Set(reviewedCreations.map(\.operation)).count == reviewedCreations.count,
              reviewedCreations.allSatisfy({ receipt in
                  guard receipt.isValid else { return false }
                  if let draft = pendingCreations[receipt.operation] {
                      return receipt.status == .needsReview && receipt.fingerprint == ReviewedGroupCreation.fingerprint(draft)
                  }
                  return receipt.status != .needsReview
              }) else { throw InboxError.invalidSnapshot }
        guard removals.count <= 512,
              removals.allSatisfy({ $0.isValid && $0.peer != account && directory?.removedContacts?.contains($0.peer) != true }),
              Set(removals.map(\.peer)).count == removals.count,
              Set(removals.map(\.operation)).count == removals.count,
              directory?.removedContacts?.contains(account) != true else { throw InboxError.invalidSnapshot }
        guard privacy.count <= 512, privacy.allSatisfy({ $0.isValid && $0.peer != account }),
              Set(privacy.map(\.operation)).count == privacy.count,
              Set(privacy.map(\.peer)).count == privacy.count else { throw InboxError.invalidSnapshot }
        guard remarks.count <= 512, remarks.allSatisfy({ $0.isValid && $0.peer != account }),
              Set(remarks.map(\.operation)).count == remarks.count,
              Set(remarks.map(\.peer)).count == remarks.count else { throw InboxError.invalidSnapshot }
        guard events.count <= 512, events.allSatisfy({ $0.isValid && $0.peerKey != account.lowercased() }),
              Set(events.map(\.id)).count == events.count,
              events == events.sorted(by: IncomingFriendEvent.ordered),
              events.lazy.compactMap(\.protectedPacket).reduce(0, { $0 + $1.count }) <= 512 * 1024,
              acceptances.count <= 512, acceptances.allSatisfy(\.isValid),
              peers.count == acceptances.count, Set(peers).count == peers.count,
              !peers.contains(account.lowercased()), Set(acceptances.map(\.operation)).count == acceptances.count
        else { throw InboxError.invalidSnapshot }
        guard version == 1, self.account == account, cursor.count <= 4096 else { throw InboxError.invalidSnapshot }
        guard sqlite || (messages.count <= Self.maxMessages &&
              messages.reduce(0, { $0 + $1.protectedAttachmentBytes }) <= Self.maxAttachmentEvidenceBytes &&
              messages.reduce(0, { $0 + ($1.embeddedQuote.map { $0.textBudget + $0.linkBudget } ?? 0) })
                  <= Self.maxEmbeddedQuoteBytes)
        else { throw InboxError.overLimit }
        guard
              Set(messages.map(\.key)).count == messages.count,
              deferred.count <= DeferredProjectionBudget.items,
              sqlite || messages.reduce(0, { $0 + ($1.attachedLink?.channelsCoverPacket?.count ?? 0) }) <= 512 * 1024,
              deferred.reduce(0, { $0 + $1.payload.count }) <= DeferredProjectionBudget.bytes,
              (deferredOverflow?.count ?? 0) <= DeferredProjectionBudget.archiveItems,
              (deferredOverflow?.reduce(0, { $0 + $1.payload.count }) ?? 0) <= DeferredProjectionBudget.archiveBytes,
              unread.values.allSatisfy({ $0 > 0 && (sqlite || $0 <= Self.maxMessages) }),
              sqlite || (recalled?.count ?? 0) <= Self.maxMessages,
              sqlite || (recallAttempts?.count ?? 0) <= Self.maxMessages,
              Set((recallAttempts ?? []).map(\.key)).count == (recallAttempts?.count ?? 0),
              recallAttempts?.allSatisfy({ item in
                  !item.key.threadID.isEmpty && item.key.threadID.utf8.count <= 256 &&
                      TextDelivery.validServerID(item.key.serverOrLocalID) &&
                      TextDelivery.protocolID(for: item.sourceOperation) != 0 &&
                      !(recalled?.contains(item.key) ?? false)
              }) ?? true,
              (quoteBlockedThreads?.count ?? 0) <= 8_000,
              quoteBlockedThreads?.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) ?? true,
              recalled?.allSatisfy({
                  !$0.threadID.isEmpty && $0.threadID.utf8.count <= 512 &&
                      TextDelivery.validServerID($0.serverOrLocalID)
              }) ?? true,
              Set(messages.compactMap(\.delivery?.clientID)).count ==
                  messages.lazy.compactMap(\.delivery).count,
              messages.allSatisfy({ message in
                  !message.id.isEmpty && !message.threadID.isEmpty &&
                      message.threadID.utf8.count <= 512 && message.timestamp.isFinite &&
                      (message.delivery?.validates(message: message, in: account) ?? true) &&
                      (message.quoteServerID.map { TextDelivery.validServerID($0) && $0 != message.id } ?? true) &&
                      (message.embeddedQuote.map { excerpt in
                          guard let target = message.quoteKey else { return false }
                          return !message.isLocal && message.delivery == nil && excerpt.isValid &&
                              recalled?.contains(target) != true
                      } ?? true) &&
                      (message.mentionIDs.map { ids in
                          ids.count <= 128 && Set(ids).count == ids.count &&
                              ids.allSatisfy { MentionScope.validID($0) || (!message.isLocal && $0 == "notify@all") }
                      } ?? true) &&
                      (message.localMentionEveryone == nil || (message.localMentionEveryone == true &&
                          message.isLocal && message.delivery != nil && GroupCreationDraft.validRoom(message.threadID) &&
                          message.mentionIDs == nil && message.body.hasPrefix(MentionScope.everyonePrefix) &&
                          !message.body.dropFirst(MentionScope.everyonePrefix.count)
                              .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          message.localPicture == nil && message.attachedImage == nil && message.attachedFile == nil &&
                          message.attachedVideo == nil && message.attachedVoice == nil && message.attachedSticker == nil &&
                          message.attachedLink == nil && message.attachedForward == nil && !message.hasStaticCard)) &&
                      (message.groupSenderID.map { !message.isLocal && !message.outgoing && MentionScope.validID($0) } ?? true) &&
                      (message.localPicture == nil || (message.localPicture == true && message.isLocal &&
                          message.delivery != nil && message.delivery?.phase != .queued &&
                          (message.body == "图片" || message.body == "消息已撤回") &&
                          message.quoteServerID == nil && message.mentionIDs == nil && message.attachedImage == nil)) &&
                      (message.originalPhotoSource.map {
                          $0.isValid && message.localPicture == true && message.body == "图片"
                      } ?? true) &&
                      (message.attachedImage.map { $0.isValid && !message.isLocal && message.quoteServerID == nil } ?? true) &&
                      (message.attachedFile.map {
                          $0.isValid && message.body == "文件" && message.quoteServerID == nil &&
                              message.attachedImage == nil && message.localPicture == nil &&
                              (!message.isLocal || ($0.protectedPacket == nil && $0.byteCount != nil &&
                                  message.delivery != nil && message.delivery?.phase != .queued))
                      } ?? true) &&
                      (message.attachedVideo.map {
                          $0.isValid && message.body == "视频" && message.quoteServerID == nil &&
                              message.attachedImage == nil && message.attachedFile == nil && message.localPicture == nil &&
                              (message.isLocal || $0.originalSource == nil) &&
                              (!message.isLocal || ($0.protectedPacket == nil && $0.seconds != nil &&
                                  message.delivery != nil && message.delivery?.phase != .queued))
                      } ?? true) &&
                      (message.attachedVoice.map {
                          $0.isValid && message.body == "语音" && message.quoteServerID == nil &&
                              message.attachedImage == nil && message.attachedFile == nil &&
                              message.attachedVideo == nil && message.localPicture == nil &&
                              (message.isLocal || $0.localPart == nil) &&
                              (!message.isLocal || ($0.protectedPacket == nil && $0.durationMS != nil &&
                                  message.delivery != nil && message.delivery?.phase != .queued))
                      } ?? true) &&
                      (message.attachedSticker.map {
                          $0.isValid && message.body == "表情" && message.quoteServerID == nil &&
                              message.attachedImage == nil && message.attachedFile == nil &&
                              message.attachedVideo == nil && message.attachedVoice == nil && message.localPicture == nil &&
                              (!message.isLocal || (!$0.hasRenderableSource && $0.digest != nil &&
                                  message.delivery != nil && message.delivery?.phase != .queued))
                      } ?? true) &&
                      (message.attachedLink.map {
                          $0.isValid && message.body == "链接卡片" && message.quoteServerID == nil &&
                              message.attachedImage == nil && message.attachedFile == nil &&
                              message.attachedVideo == nil && message.attachedVoice == nil &&
                              message.attachedSticker == nil && message.localPicture == nil &&
                              (message.isLocal
                                  ? ($0.canSend && message.delivery != nil && message.delivery?.phase != .queued)
                                  : $0.thumbnailURL == nil)
                      } ?? true) &&
                      (message.attachedForward.map {
                          $0.isValid && (!message.isLocal || ((message.delivery?.forwardBatch?.combinedCard == true || message.delivery?.forwardBatch?.card == .record) && message.isLocalForwardPreview)) && message.body == "合并转发" &&
                              message.attachedImage == nil && message.attachedFile == nil &&
                              message.attachedVideo == nil && message.attachedVoice == nil &&
                              message.attachedSticker == nil && message.attachedLink == nil &&
                              message.localPicture == nil && message.quoteServerID == nil
                      } ?? true) &&
                      message.validStaticCard && message.validSystemNotice && message.validCallHistory &&
                      message.validApplicationMessage && message.validRichCard
              }) else { throw InboxError.invalidSnapshot }
        try directory?.validate()
    }
}

protocol InboxPersistence {
    func load() throws -> Data?
    func save(_ data: Data) throws
}

/// Smaller checkpoints remain plain JSON for compatibility. Larger live
/// snapshots may be saved in a bounded, integrity-checked LZFSE envelope.
enum InboxStorageEnvelope {
    static let plainLimit = 8 * 1024 * 1024
    static let expandedLimit = 32 * 1024 * 1024
    private static let magic = Data("XMInbox1\0".utf8)
    private static let headerSize = magic.count + 4 + 4 + 32

    static func pack(_ json: Data) throws -> Data {
        guard json.count <= expandedLimit else { throw InboxError.overLimit }
        guard json.count > plainLimit else { return json }
        var payload = Data(count: json.count - headerSize - 1)
        let count = payload.withUnsafeMutableBytes { dst in
            json.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                    src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_LZFSE)
            }
        }
        // Compression is optional; incompressible JSON stays readable.
        guard count > 0, count + headerSize < json.count else { return json }
        payload.removeSubrange(count..<payload.count)
        var result = magic
        var size = UInt32(json.count).bigEndian
        withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
        var packedSize = UInt32(count).bigEndian
        withUnsafeBytes(of: &packedSize) { result.append(contentsOf: $0) }
        result.append(contentsOf: SHA256.hash(data: json))
        result.append(payload)
        return result
    }

    static func unpack(_ file: Data) throws -> Data {
        guard file.count <= expandedLimit else { throw InboxError.overLimit }
        guard file.starts(with: magic) else { return file }
        guard file.count > headerSize else { throw InboxError.invalidSnapshot }
        let size = file.dropFirst(magic.count).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let packedSize = file.dropFirst(magic.count + 4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard size > plainLimit, size <= expandedLimit, file.count < size,
              packedSize == file.count - headerSize else { throw InboxError.invalidSnapshot }
        let digest = file.dropFirst(magic.count + 8).prefix(32)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK
        else { throw InboxError.invalidSnapshot }
        defer { compression_stream_destroy(stream) }

        // One extra byte detects an understatement without allowing expansion
        // beyond the file's independently validated upper bound.
        var json = Data(count: size + 1)
        let complete = json.withUnsafeMutableBytes { dst in
            file.withUnsafeBytes { src in
                stream.pointee.src_ptr = src.bindMemory(to: UInt8.self).baseAddress!.advanced(by: headerSize)
                stream.pointee.src_size = src.count - headerSize
                stream.pointee.dst_ptr = dst.bindMemory(to: UInt8.self).baseAddress!
                stream.pointee.dst_size = dst.count
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                return status == COMPRESSION_STATUS_END && stream.pointee.src_size == 0 && stream.pointee.dst_size == 1
            }
        }
        guard complete else { throw InboxError.invalidSnapshot }
        json.removeLast()
        guard digest.elementsEqual(SHA256.hash(data: json)) else { throw InboxError.invalidSnapshot }
        return json
    }
}

struct DiskInbox: InboxPersistence, Sendable {
    let url: URL
    let liveCheckpoint: Bool

    init(url: URL, liveCheckpoint: Bool = false) {
        self.url = url
        self.liveCheckpoint = liveCheckpoint
    }

    private var maxSize: Int { liveCheckpoint ? InboxStorageEnvelope.expandedLimit : InboxStorageEnvelope.plainLimit }

    static func appSupport(for account: String? = nil) throws -> DiskInbox {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false
        )
        let name: String
        if let account {
            let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
            name = "account-" + digest + "-inbox-v1.json"
        } else {
            name = "offline-inbox-v1.json"
        }
        return .init(url: base
            .appendingPathComponent("XiaoeMei", isDirectory: true)
            .appendingPathComponent(name), liveCheckpoint: account != nil)
    }

    func storedByteCount() throws -> Int64 {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var info = stat()
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            if Darwin.lstat(path, &info) != 0, errno != ENOENT { throw CocoaError(.fileReadUnknown) }
        }
        if info.st_mode == 0 { return 0 }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else { throw CocoaError(.fileReadUnknown) }
        return info.st_size
    }

    func load() throws -> Data? {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let descriptor = try url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0, errno != ENOENT { throw CocoaError(.fileReadUnknown) }
            return fd
        }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0
        else { throw CocoaError(.fileReadUnknown) }
        guard info.st_size <= maxSize else { throw InboxError.overLimit }
        let expected = Int(info.st_size)
        var data = Data()
        data.reserveCapacity(expected)
        while data.count < expected {
            guard let piece = try handle.read(upToCount: min(512 * 1024, expected - data.count)), !piece.isEmpty
            else { throw CocoaError(.fileReadUnknown) }
            data.append(piece)
        }
        guard try handle.read(upToCount: 1)?.isEmpty != false else { throw CocoaError(.fileReadUnknown) }
        return liveCheckpoint ? try InboxStorageEnvelope.unpack(data) : data
    }

    func save(_ data: Data) throws {
        guard data.count <= maxSize else { throw InboxError.overLimit }
        let payload = liveCheckpoint ? try InboxStorageEnvelope.pack(data) : data
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try payload.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try payload.write(to: url, options: .atomic)
        #endif
    }
}

enum InboxStatus: Equatable {
    case ready, caughtUp, updated(Int), continuing(Int), storageLimit, failed

    var title: String {
        switch self {
        case .ready: AppLanguage.text("演示收件箱")
        case .caughtUp: AppLanguage.text("已是最新")
        case .updated(let count): AppLanguage.text("chat.sync.count", defaultValue: "已同步 \(count) 条")
        case .continuing(let count): count > 0 ? AppLanguage.text("chat.sync.more", defaultValue: "已同步 \(count) 条，仍有待同步消息") : AppLanguage.text("仍有待同步消息")
        case .storageLimit: AppLanguage.text("本机收件箱已达上限")
        case .failed: AppLanguage.text("未能更新")
        }
    }
}

/// One serial executor for each account store's receive preparation and writes.
private actor InboxReceiveStorageWorker {
    func run<Value: Sendable>(_ work: @Sendable () throws -> Value) throws -> Value {
        try work()
    }
}

@Observable
final class DemoStore {
    private let knownChats: [Chat] = [
        .init(id: "demo_lin", title: "林一", symbol: "leaf.fill", tint: 0, group: false),
        .init(id: "demo_book@chatroom", title: "周末读书会", symbol: "books.vertical.fill", tint: 1, group: true),
        .init(id: "demo_yu", title: "小雨", symbol: "cloud.rain.fill", tint: 2, group: false),
        .init(id: "demo_notes", title: "随手记", symbol: "note.text", tint: 3, group: false),
    ]

    private let source: (any SyncPacketSource)?
    private let boundAccount: String
    private let disk: (any InboxPersistence)?
    private let sqliteInbox: SQLiteInbox?
    private var inboxGeneration: Int64?
    private(set) var storageSpaceShortage = false
    private(set) var storageDatabaseMissing = false
    @ObservationIgnored private let receiveStorageWorker = InboxReceiveStorageWorker()
    @ObservationIgnored private var receiveCommitInProgress = false
    @ObservationIgnored private var deferredDraftWrites: [String: () -> Void] = [:]

    func afterReceiveCommit(for thread: String, _ action: @escaping () -> Void) -> Bool {
        guard receiveCommitInProgress, deferredDraftWrites.count < 48 || deferredDraftWrites[thread] != nil else { return false }
        deferredDraftWrites[thread] = action
        return true
    }

    @ObservationIgnored private var deferredLocalRead = Set<String>()
    @ObservationIgnored private var deferredVisibleReads = Set<MessageKey>()
    @ObservationIgnored private var scopedChangedThreads: Set<String>?
    @ObservationIgnored private var scopedSummaryChanges: SQLiteInbox.Summary?
    private var fullTimelineRevision = UUID()
    private var threadTimelineRevisions: [String: UUID] = [:]
    func timelineRevision(for thread: String) -> UUID {
        threadTimelineRevisions[thread] ?? fullTimelineRevision
    }
    @ObservationIgnored private var metadataOnlyChange = false
    @ObservationIgnored private var timelineRows: [MessageKey: [ChatMessage]] = [:]
    @ObservationIgnored private var timelineServices: [MessageKey: [ChatMessage]] = [:]
    @ObservationIgnored private var timelineReadBoundaries: [String: ConversationReadBoundary] = [:]
    @ObservationIgnored private var timelineCachedThread: String?
    @ObservationIgnored private var rosterMemberIndex: [String: (hasSelf: Bool, byID: [String: GroupMember])] = [:]
    private(set) var timelineContentRevision = UUID()
    private let oldPreferences: UserDefaults?
    private let oldKey = "xiaomei.offline-demo.messages.v1"
    private(set) var snapshot: InboxSnapshot {
        didSet {
            rosterMemberIndex.removeAll(keepingCapacity: true)
            inboxSearchRevision = UUID()
            let rowsChanged = !metadataOnlyChange && !oldValue.sharesMessages(with: snapshot)
            if rowsChanged { mentionIndex = nil }
            if rowsChanged || oldValue.recalled != snapshot.recalled {
                if sqliteInbox != nil {
                    conversationIndex = nil
                    let revision = UUID()
                    if let affected = scopedChangedThreads, threadTimelineRevisions.count + affected.count < 8_192 {
                        for thread in affected { threadTimelineRevisions[thread] = revision }
                        if let delta = scopedSummaryChanges, var cached = databaseSummary {
                            cached.threads.subtract(affected)
                            cached.threads.formUnion(delta.threads)
                            for thread in affected { cached.latest[thread] = delta.latest[thread] }
                            databaseSummary = cached
                        } else if !affected.isEmpty { databaseSummary = nil }
                        if let cachedThread = timelineCachedThread, affected.contains(cachedThread) {
                            timelineRows = [:]; timelineServices = [:]; timelineReadBoundaries = [:]
                        }
                    } else {
                        fullTimelineRevision = revision
                        threadTimelineRevisions = [:]; databaseSummary = nil
                        timelineRows = [:]; timelineServices = [:]; timelineReadBoundaries = [:]
                    }
                    timelineContentRevision = revision
                } else { refreshConversationIndex(from: oldValue, rowsChanged: rowsChanged) }
                conversationHistoryRevision = UUID()
            }
        }
    }
    private(set) var inboxSearchRevision = UUID()
    @ObservationIgnored private var mentionIndex: LocalMentionIndex?
    private struct ConversationIndex {
        var rows: [String: [ChatMessage]]
        var latest: [String: ChatMessage]
        var ordered: [String: [ChatMessage]] = [:]
        var used: [String] = []
    }
    @ObservationIgnored private var conversationIndex: ConversationIndex?
    private var conversationHistoryRevision = UUID()
    private(set) var status: InboxStatus = .ready
    private(set) var lastReceiveCode: InboxReceiveCode?
    private(set) var lastReceivedRows: [ChatMessage] = []
    @ObservationIgnored private var databaseSummary: SQLiteInbox.Summary?
    private var isOpen = false
    private var forwardingBatch = false
    private var activeText: Set<MessageKey> = []
    private(set) var voiceSendProgress: VoiceSendProgress?
    private var reservedVoiceKeys: Set<MessageKey> = []
    @ObservationIgnored private var voiceRetryMemory: (batch: UUID, deadline: ContinuousClock.Instant, audio: VoiceRetryAudio)?
    @ObservationIgnored private var voiceRetryEpoch = UUID()
    @ObservationIgnored private var voiceRetryExpiry: Task<Void, Never>?
    private var attachmentDrafts: [String: ConversationAttachmentDraft] = [:]
    private(set) var attachmentBatchProgress: AttachmentBatchProgress?
    var pictureBatchProgress: AttachmentBatchProgress? {
        attachmentBatchProgress?.kind == .picture ? attachmentBatchProgress : nil
    }
    private var activeRecalls: Set<MessageKey> = []
    private var activeAcceptances: Set<String> = []
    private var activeRemarks: Set<String> = []
    private var activePrivacy: Set<String> = []
    private var activeContactRemovals: Set<String> = []
    private(set) var creatingGroup = false
    private var activeGroupEdit: GroupEditAttempt?
    private var activeThreadPreference: ThreadPreferenceAttempt?
    private var activeConversationRead: ConversationReadAttempt?
    private(set) var directoryStatus: DirectoryStatus = .ready
    private var notificationReaders: [UUID: String] = [:]

    convenience init() {
        self.init(
            source: FixturePacketSource(), disk: try? DiskInbox.appSupport(),
            oldPreferences: .standard
        )
    }

    init(source: any SyncPacketSource, disk: (any InboxPersistence)?, oldPreferences: UserDefaults? = nil) {
        self.source = source
        self.boundAccount = source.account
        self.disk = disk
        self.sqliteInbox = nil
        self.oldPreferences = oldPreferences
        self.snapshot = .init(account: boundAccount)
        open()
    }

    convenience init(liveAccount: String, disk: any InboxPersistence) {
        self.init(liveAccount: liveAccount, disk: disk, sqlite: nil) {
            .init(snapshot: try Self.loadSnapshot(for: liveAccount, from: disk))
        }
    }

    private init(liveAccount: String, disk: (any InboxPersistence)?, sqlite: SQLiteInbox?,
                 load: () throws -> SQLiteInbox.Loaded) {
        self.source = nil
        self.boundAccount = liveAccount
        self.disk = disk
        self.sqliteInbox = sqlite
        self.oldPreferences = nil
        self.snapshot = .init(account: boundAccount)
        open(load)
    }

    /// Transfer the validated state off the main thread. Publishing the
    /// migration itself requires the caller's current authenticated lease.
    struct PreparedLiveInbox: @unchecked Sendable {
        fileprivate let account: String
        fileprivate let disk: DiskInbox
        fileprivate let sqlite: SQLiteInbox?
        fileprivate let loaded: Result<SQLiteInbox.Loaded, InboxError>
    }

    @MainActor
    static func openLiveInbox(account: String, disk: DiskInbox, sqlite: SQLiteInbox? = nil,
                              permitted: () -> Bool) async -> DemoStore? {
        guard !Task.isCancelled, permitted() else { return nil }
        var prepared = await prepareLiveInbox(account: account, disk: disk, sqlite: sqlite)
        guard !Task.isCancelled, permitted() else { return nil }
        if let sqlite, let generation = (try? prepared.loaded.get())?.generation {
            // The account/lease has been rechecked. Upgrade the derived
            // indexes off main before exposing this existing inbox.
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                try sqlite.ensureTimeline(account: account, generation: generation)
            }
            do {
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            } catch is CancellationError { return nil }
              catch {
                let issue = error as? InboxError ?? .invalidSnapshot
                prepared = .init(account: account, disk: disk, sqlite: sqlite, loaded: .failure(issue))
            }
            guard !Task.isCancelled, permitted() else { return nil }
        }
        return openPreparedLiveInbox(prepared)
    }

    static func prepareLiveInbox(account: String, disk: DiskInbox, sqlite: SQLiteInbox? = nil) async -> PreparedLiveInbox {
        let worker = Task.detached(priority: .userInitiated) {
            let loaded: Result<SQLiteInbox.Loaded, InboxError>
            do {
                try Task.checkCancellation()
                if let sqlite {
                    guard sqlite.legacy.url == disk.url else { throw InboxError.invalidSnapshot }
                    loaded = .success(try sqlite.load(account: account, light: true))
                } else {
                    loaded = .success(.init(snapshot: try loadSnapshot(for: account, from: disk)))
                }
            } catch InboxError.noSpace {
                loaded = .failure(.noSpace)
            } catch InboxError.missingDatabase {
                loaded = .failure(.missingDatabase)
            } catch {
                loaded = .failure(.invalidSnapshot)
            }
            return PreparedLiveInbox(account: account, disk: disk, sqlite: sqlite, loaded: loaded)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    @MainActor
    static func openPreparedLiveInbox(_ prepared: PreparedLiveInbox) -> DemoStore {
        DemoStore(liveAccount: prepared.account, disk: prepared.disk, sqlite: prepared.sqlite) {
            try prepared.loaded.get()
        }
    }

    private static func loadSnapshot(for account: String, from disk: (any InboxPersistence)?) throws -> InboxSnapshot? {
        guard let disk else { throw InboxError.invalidSnapshot }
        guard let stored = try disk.load() else { return nil }
        let loaded = try JSONDecoder().decode(InboxSnapshot.self, from: stored)
        try loaded.validate(for: account)
        return loaded
    }

    private func open() {
        open {
            if let sqliteInbox { return try sqliteInbox.load(account: boundAccount, light: true) }
            return .init(snapshot: try Self.loadSnapshot(for: boundAccount, from: disk))
        }
    }

    private func open(_ load: () throws -> SQLiteInbox.Loaded) {
        do {
            let checkpoint = try load()
            var opened = checkpoint.snapshot
            if let sqliteInbox {
                let initial = checkpoint.snapshot ?? .init(account: boundAccount)
                let generation = try checkpoint.generation ?? sqliteInbox.initialize(initial)
                try sqliteInbox.ensureTimeline(account: boundAccount, generation: generation)
                try sqliteInbox.finishMigration()
                inboxGeneration = generation
                opened = sqliteInbox.deferHistory(initial, generation: generation)
                storageSpaceShortage = false
                storageDatabaseMissing = false
            }
            if let loaded = opened {
                snapshot = loaded
                var recovered = loaded
                let recoverSubmissions: Bool
                if let sqliteInbox, let inboxGeneration {
                    recoverSubmissions = try sqliteInbox.hasPending(4, account: boundAccount, generation: inboxGeneration)
                } else { recoverSubmissions = true }
                if recoverSubmissions {
                    recovered.messages = try recovered.checkedMessages()
                    for i in recovered.messages.indices where recovered.messages[i].delivery?.phase == .submitting {
                        recovered.messages[i].delivery?.phase = .needsReview
                    }
                }
                for i in (recovered.recallAttempts ?? []).indices
                    where recovered.recallAttempts?[i].phase == .submitting {
                    recovered.recallAttempts?[i].phase = .needsReview
                }
                for (thread, attempt) in loaded.readAttempts ?? [:] where attempt.status == .submitting {
                    recovered.readAttempts?[thread]?.status = .needsReview
                }
                recovered = replayDeferred(in: recovered)
                Self.pruneFriendPackets(&recovered, at: Date())
                if recovered != loaded {
                    do { try commitRecallProjection(recovered) }
                    catch {
                        // Never publish unpersisted saved copies.
                        recovered.localRecallHistory = loaded.localRecallHistory
                        // If a locally known recall cannot be written out, it
                        // still must not expose the old plaintext on screen.
                        snapshot = recovered
                        throw error
                    }
                }
            } else {
                var next = try source.map { try collect(since: snapshot, source: $0, countUnread: false) } ?? snapshot
                let cached = oldPreferences?.data(forKey: oldKey).flatMap {
                    try? JSONDecoder().decode([ChatMessage].self, from: $0)
                } ?? []
                let allowed = Set(knownChats.map(\.id))
                var seen = Set(next.messages.map(\.key))
                next.messages += cached.prefix(500).filter {
                    $0.outgoing && $0.isLocal && allowed.contains($0.threadID) &&
                        seen.insert($0.key).inserted
                }
                try commit(next)
                oldPreferences?.removeObject(forKey: oldKey)
            }
            status = snapshot.syncContinuation == nil ? .ready : .continuing(0)
            directoryStatus = snapshot.directory?.more == true ? .partial : .ready
            isOpen = true
        } catch InboxError.noSpace {
            storageSpaceShortage = true
            status = .storageLimit
        } catch InboxError.missingDatabase {
            storageDatabaseMissing = true
            status = .failed
        } catch {
            status = .failed
        }
    }

    var chats: [Chat] {
        let deleted = snapshot.deletedConversations ?? []
        let seed = (source == nil ? [] : knownChats).filter { !deleted.contains($0.id) }
        let known = Set(seed.map(\.id))
        let pinnedDirectoryIDs = Set((snapshot.directory?.contacts.keys.map { $0 } ?? [])
            .filter { id in
                id != boundAccount && !id.isEmpty && isPinned(id) &&
                    !deleted.contains(id) && !isContactRemoved(id) && !isGroupDeparted(id)
            })
        let pinnedPreferenceIDs = Set((snapshot.threadPreferences?.keys.map { $0 } ?? [])
            .filter { id in
                id != boundAccount && !id.isEmpty && isPinned(id) &&
                    !deleted.contains(id) && !isContactRemoved(id) && !isGroupDeparted(id)
            })
        let discovered = knownConversationIDs()
            .union((snapshot.directory?.createdRooms ?? []).subtracting(deleted))
            .union(pinnedDirectoryIDs)
            .union(pinnedPreferenceIDs)
            .subtracting(known)
        return seed + discovered.sorted().map(describe)
    }

    private func describe(_ id: String) -> Chat {
        if id == Chat.fileTransferID { return .fileTransfer }
        let group = id.hasSuffix("@chatroom") || id.hasSuffix("@im.chatroom")
        let fallback = snapshot.directory?.createdRooms?.contains(id) == true ? "新建群聊" : id
        return .init(id: id, title: snapshot.directory?.contacts[id]?.preferredName ?? fallback,
                     symbol: group ? "person.2.fill" : "person.fill", tint: 0, group: group)
    }

    func chatSummary(for id: String) -> Chat? {
        guard !id.isEmpty, snapshot.deletedConversations?.contains(id) != true else { return nil }
        if source != nil, let hit = knownChats.first(where: { $0.id == id }) { return hit }
        if id == Chat.fileTransferID { return .fileTransfer }
        if snapshot.directory?.contacts[id] != nil || knownConversationIDs().contains(id) ||
            snapshot.directory?.createdRooms?.contains(id) == true {
            return describe(id)
        }
        return nil
    }

    func hasDirectChat(id: String) -> Bool {
        guard !id.isEmpty, !id.hasSuffix("@chatroom"), !id.hasSuffix("@im.chatroom") else { return false }
        return chatSummary(for: id) != nil
    }

    func knownGroupChat(_ id: String) -> Chat? {
        guard GroupCreationDraft.validRoom(id), isKnownIdentity(id),
              !isGroupDeparted(id), !isGroupDeparturePending(id) else { return nil }
        return describe(id)
    }

    /// Like the desktop route, the exact built-in destination needs no prior
    /// contact or message. This does not add a contact, thread row or grant.
    var fileTransferConversation: Chat? {
        guard hasOpenLiveInbox, boundAccount.caseInsensitiveCompare(Chat.fileTransferID) != .orderedSame else { return nil }
        return .fileTransfer
    }

    func directorySortKey(_ chat: Chat) -> DirectorySortKey {
        let profile = snapshot.directory?.contacts[chat.id]
        let label = currentTitle(chat)
        let hint = profile.flatMap { row in
            row.remark == label ? row.remarkPinyin : row.nickname == label ? row.nicknamePinyin : nil
        }
        return .init(label: label, id: chat.id, pronunciation: hint)
    }

    func memberSortKey(_ row: GroupMember, includePrivate: Bool = true) -> DirectorySortKey {
        let profile = isContactRemoved(row.id) ? nil : snapshot.directory?.contacts[row.id]
        if includePrivate, let profile, let remark = profile.remark {
            return .init(label: remark, id: row.id, pronunciation: profile.remarkPinyin)
        }
        // A room-local name has no stored contact pronunciation.
        let hint = profile.flatMap { row.displaysNickname == true && $0.nickname == row.displayName ? $0.nicknamePinyin : nil }
        return .init(label: row.displayName, id: row.id, pronunciation: hint)
    }

    func directoryMatches(_ query: String = "", includeFileTransfer: Bool = false) -> [Chat] {
        let peerQuery = PeerSearchQuery(query)
        let rows = directoryRows(adding: chats, includeFileTransfer: includeFileTransfer)
        return rows.filter {
            !isContactRemoved($0.id) && !isGroupDeparted($0.id) &&
                (peerQuery.isEmpty || matchesIdentity($0, query: peerQuery))
        }.sortedByDirectoryKey(directorySortKey)
    }

    /// Address-book presentation only. A category never grants membership
    /// or changes the checks for opening or sending to a conversation.
    func categorizedDirectory(_ query: String = "") -> [ConversationCategory: [Chat]] {
        var buckets: [ConversationCategory: [Chat]] = [:]
        for row in directoryMatches(query) where
            !row.isFileTransfer && row.id.caseInsensitiveCompare(boundAccount) != .orderedSame {
            let profile = snapshot.directory?.contacts[row.id]
            guard let category = ConversationCategory.classify(row.id, business: profile?.businessKind) else { continue }
            let chat = if category == .group && !row.group {
                Chat(id: row.id, title: row.title, symbol: "person.2.fill", tint: row.tint, group: true)
            } else { row }
            buckets[category, default: []].append(chat)
        }
        return buckets
    }

    func wecomDirectory(_ query: String = "") -> [Chat] {
        directoryMatches(query).filter { row in
            !row.isFileTransfer &&
                row.id.caseInsensitiveCompare(boundAccount) != .orderedSame &&
                (row.id.hasSuffix("@openim") || snapshot.directory?.contacts[row.id]?.isWeComContact == true)
        }
    }

    func pendingDirectoryBusinessTypes(limit: Int = 32) -> [String] {
        guard source == nil, isOpen else { return [] }
        let directory = snapshot.directory ?? .init()
        let peers = directoryNamePeers(directory)
        return Array(peers.sorted().lazy.filter {
            directory.contacts[$0]?.businessKind == nil && ConversationCategory.peerFamily($0) == 3 &&
                self.permitsDirectoryNameLookup($0, knownPeers: peers)
        }.prefix(max(0, min(limit, 64))))
    }

    private func canOpenNewDirectChat(_ id: String) -> Bool {
        hasOpenLiveInbox && id.caseInsensitiveCompare(boundAccount) != .orderedSame &&
            snapshot.directory?.identities.contains(id) == true &&
            ConversationCategory.peerFamily(id) == 4 && canMessageIdentity(id)
    }

    func newDirectChat(_ id: String) -> Chat? {
        canOpenNewDirectChat(id) ? describe(id) : nil
    }

    func newDirectChatCandidates(_ query: String) -> [Chat] {
        guard hasOpenLiveInbox else { return [] }
        return directoryMatches(query).filter { canOpenNewDirectChat($0.id) }
    }

    private func directoryRows(adding threads: [Chat], includeFileTransfer: Bool) -> [Chat] {
        let known = Set(threads.map(\.id))
        var identities = snapshot.directory?.identities ?? []
        if includeFileTransfer, let helper = fileTransferConversation { identities.insert(helper.id) }
        return threads + identities.subtracting(known).map(describe)
    }

    func isKnownIdentity(_ id: String) -> Bool {
        if id == Chat.fileTransferID { return fileTransferConversation != nil }
        if snapshot.directory?.identities.contains(id) == true || snapshot.directory?.createdRooms?.contains(id) == true ||
            isContactRemoved(id) || isGroupDeparted(id) { return true }
        if source != nil && knownChats.contains(where: { $0.id == id }) { return true }
        return knownConversationIDs().contains(id)
    }

    func isContactRemoved(_ id: String) -> Bool { snapshot.directory?.removedContacts?.contains(id) == true }

    func isCachedOrdinaryContact(_ peer: String) -> Bool {
        guard hasOpenLiveInbox, let directory = snapshot.directory, directory.identities.contains(peer),
              !isContactRemoved(peer), GroupCreationDraft.validMember(peer, own: boundAccount) else { return false }
        return ConversationCategory.classify(peer, business: directory.contacts[peer]?.businessKind) == .direct
    }

    /// Share only the authenticated account itself or a currently saved, shareable contact.
    func permitsContactCard(_ peer: String) -> Bool {
        guard hasOpenLiveInbox, DirectoryCache.validID(peer), !peer.contains("@"),
              !peer.contains(where: { $0.isWhitespace }), peer != Chat.fileTransferID else { return false }
        if peer == boundAccount { return true }
        guard peer != "self", snapshot.directory?.identities.contains(peer) == true,
              !isContactRemoved(peer), contactRemovalAttempt(for: peer) == nil else { return false }
        switch ConversationCategory.peerFamily(peer) {
        case 3, 4: return snapshot.directory?.contacts[peer]?.businessKind != .other
        default: return false
        }
    }

    func contactCardCandidates(_ query: String) -> [Chat] {
        guard hasOpenLiveInbox else { return [] }
        let own = Chat(id: boundAccount, title: "我的名片", symbol: "person.crop.rectangle", tint: 0, group: false)
        let terms = PeerSearchQuery(query)
        let ownNames = [own.title, own.id] + (snapshot.directory?.contacts[own.id]?.names ?? [])
        let includeOwn = permitsContactCard(own.id) && (terms.isEmpty || terms.matches(ownNames))
        return (includeOwn ? [own] : []) + directoryMatches(query).filter { $0.id != own.id && permitsContactCard($0.id) }
    }

    func isGroupDeparted(_ id: String) -> Bool { snapshot.directory?.departedRooms?.contains(id) == true }

    func isGroupDeparturePending(_ id: String) -> Bool { pendingGroupEdit(id)?.change.kind == .leave }

    func canMessageIdentity(_ id: String) -> Bool {
        isKnownIdentity(id) && !isContactRemoved(id) && contactRemovalAttempt(for: id) == nil &&
            !isGroupDeparted(id) && !isGroupDeparturePending(id)
    }

    @discardableResult
    func saveContactLabels(_ labels: [ContactLabel]) -> Bool {
        guard source == nil, isOpen, labels.count <= 4_096, labels.allSatisfy(\.isValid) else { return false }
        var seen: Set<UInt32> = []
        let deduped = labels.filter { seen.insert($0.id).inserted }
        var directory = snapshot.directory ?? .init()
        if directory.contactLabels == deduped { return true }
        directory.contactLabels = deduped
        return edit { $0.directory = directory }
    }

    func contactLabels() -> [ContactLabel] {
        (snapshot.directory?.contactLabels ?? []).sorted {
            let cmp = $0.name.localizedStandardCompare($1.name)
            return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
        }
    }

    func directContactsForPicker(_ query: String = "") -> [Chat] {
        (categorizedDirectory(query)[.direct] ?? []).filter {
            !isContactRemoved($0.id) && contactRemovalAttempt(for: $0.id) == nil
        }
    }

    func contacts(inLabel labelID: UInt32, query: String = "") -> [Chat] {
        guard labelID != 0 else { return [] }
        return directContactsForPicker(query).filter {
            snapshot.directory?.contacts[$0.id]?.labelIds?.contains(labelID) == true
        }
    }

    func contactIDs(inLabels labelIDs: Set<UInt32>) -> Set<String> {
        guard !labelIDs.isEmpty else { return [] }
        var result: Set<String> = []
        for chat in directContactsForPicker() {
            if let ids = snapshot.directory?.contacts[chat.id]?.labelIds,
               ids.contains(where: { labelIDs.contains($0) }) {
                result.insert(chat.id)
            }
        }
        return result
    }

    func labels(forContact peerID: String) -> [ContactLabel] {
        guard let ids = snapshot.directory?.contacts[peerID]?.labelIds, !ids.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: (snapshot.directory?.contactLabels ?? []).map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    func pendingContactLabelPeers(limit: Int = 2000, excluding: Set<String> = []) -> [String] {
        guard source == nil, isOpen else { return [] }
        let directory = snapshot.directory ?? .init()
        let knownPeers = directoryNamePeers(directory)
        return directContactsForPicker()
            .map(\.id)
            .filter { id in
                !id.contains("@") && !excluding.contains(id) && directory.contacts[id]?.labelIds == nil &&
                    permitsDirectoryNameLookup(id, knownPeers: knownPeers)
            }
            .prefix(max(0, limit))
            .map { $0 }
    }

    @discardableResult
    func rememberContactLabels(_ rows: [ContactProfile], requested: [String]) -> Bool {
        let peers = Set(requested)
        guard source == nil, isOpen, (1...2).contains(peers.count), requested.count == peers.count,
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ peers.contains($0.id) && $0.hasValidNames }) else { return false }
        var directory = snapshot.directory ?? .init()
        let knownPeers = directoryNamePeers(directory)
        guard peers.allSatisfy({ permitsDirectoryNameLookup($0, knownPeers: knownPeers) }) else { return false }
        var changed = false
        for row in rows {
            let original = directory.contacts[row.id]
            let nextLabelIds = row.labelIds ?? []
            let updated: ContactProfile
            if var preserved = original {
                if preserved.preferredName != row.id,
                   preserved.displayName != preserved.alias || preserved.remark != nil {
                    preserved.businessKind = row.businessKind ?? preserved.businessKind
                    preserved.labelIds = nextLabelIds
                    preserved.pinned = row.pinned ?? preserved.pinned
                    preserved.muted = row.muted ?? preserved.muted
                    preserved.isOpenIM = row.isOpenIM ?? preserved.isOpenIM
                    preserved.corpName = row.corpName ?? preserved.corpName
                    preserved.openIMAppId = row.openIMAppId ?? preserved.openIMAppId
                    preserved.sex = row.sex ?? preserved.sex
                    preserved.customInfo = row.customInfo ?? preserved.customInfo
                    preserved.province = row.province ?? preserved.province
                    preserved.city = row.city ?? preserved.city
                    preserved.country = row.country ?? preserved.country
                    preserved.signature = row.signature ?? preserved.signature
                    preserved.source = row.source ?? preserved.source
                    preserved.contactCreateTime = row.contactCreateTime ?? preserved.contactCreateTime
                    preserved.friendPrivacy = row.friendPrivacy ?? preserved.friendPrivacy
                    updated = preserved
                } else {
                    var next = row
                    if next.businessKind == nil { next.businessKind = preserved.businessKind }
                    if next.pinned == nil { next.pinned = preserved.pinned }
                    if next.muted == nil { next.muted = preserved.muted }
                    if next.isOpenIM == nil { next.isOpenIM = preserved.isOpenIM }
                    if next.corpName == nil { next.corpName = preserved.corpName }
                    if next.openIMAppId == nil { next.openIMAppId = preserved.openIMAppId }
                    if next.sex == nil { next.sex = preserved.sex }
                    if next.customInfo == nil { next.customInfo = preserved.customInfo }
                    if next.province == nil { next.province = preserved.province }
                    if next.city == nil { next.city = preserved.city }
                    if next.country == nil { next.country = preserved.country }
                    if next.signature == nil { next.signature = preserved.signature }
                    if next.source == nil { next.source = preserved.source }
                    if next.contactCreateTime == nil { next.contactCreateTime = preserved.contactCreateTime }
                    if next.friendPrivacy == nil { next.friendPrivacy = preserved.friendPrivacy }
                    next.labelIds = nextLabelIds
                    updated = next
                }
            } else if directory.contacts.count < 10_000 {
                var inserted = row
                inserted.labelIds = nextLabelIds
                updated = inserted
            } else {
                continue
            }
            if original != updated {
                directory.contacts[row.id] = updated
                changed = true
            }
        }
        return !changed || edit { $0.directory = directory }
    }

    func contactsReappearingInDirectory() -> [String] {
        guard let directory = snapshot.directory else { return [] }
        return (directory.removedContacts ?? []).intersection(directory.identities).sorted()
    }

    func currentTitle(_ chat: Chat) -> String {
        chat.isFileTransfer ? Chat.fileTransfer.title : snapshot.directory?.contacts[chat.id]?.preferredName ?? chat.title
    }

    func pickerSecondaryNames(for chat: Chat) -> [String] {
        guard !chat.isFileTransfer else { return [] }
        var seen: Set<String> = [chat.id, currentTitle(chat)]
        return (snapshot.directory?.contacts[chat.id]?.names ?? []).filter { seen.insert($0).inserted }
    }

    func pickableConversations(_ query: String, scope: ConversationPickerScope, excluding picked: Set<String>) -> [Chat] {
        guard hasOpenLiveInbox else { return [] }
        return directoryMatches(query, includeFileTransfer: true).filter {
            !picked.contains($0.id) && scope.includes($0) && canReadLocalThread($0.id)
        }
    }

    private func matchesIdentity(_ chat: Chat, query: PeerSearchQuery) -> Bool {
        if chat.isFileTransfer { return query.matches([Chat.fileTransfer.title, Chat.fileTransferID]) }
        let fields = snapshot.directory?.contacts[chat.id]?.names ?? [chat.title]
        return query.matches(fields + [chat.id])
    }

    private func permitsDirectoryNameLookup(_ id: String, knownPeers: Set<String>) -> Bool {
        guard knownPeers.contains(id), id.utf8.count <= 256,
              id.caseInsensitiveCompare(boundAccount) != .orderedSame,
              !isContactRemoved(id), !isGroupDeparted(id), contactRemovalAttempt(for: id) == nil,
              !isGroupDeparturePending(id) else { return false }
        if let separator = id.firstIndex(of: "@") {
            let suffix = id[id.index(after: separator)...]
            guard separator != id.startIndex, ["openim", "chatroom", "im.chatroom", "qy_g"].contains(suffix) else { return false }
        }
        let family = ConversationCategory.peerFamily(id)
        return family != 0 && family != 1
    }

    private func eligibleDirectoryName(_ id: String, in directory: DirectoryCache, knownPeers: Set<String>) -> Bool {
        let known = directory.contacts[id]
        let legacyAlias = known.map { $0.remark == nil && $0.displayName == $0.alias && $0.displayName != id } ?? false
        let needsType = known?.businessKind == nil && ConversationCategory.peerFamily(id) == 3
        let needsPinState = known?.pinned == nil && (!id.contains("@") || id.hasSuffix("@chatroom"))
        return (known == nil || known?.preferredName == id || legacyAlias || needsType || needsPinState) &&
            (known != nil || directory.contacts.count < 10_000) && permitsDirectoryNameLookup(id, knownPeers: knownPeers)
    }

    private func directoryNamePeers(_ directory: DirectoryCache) -> Set<String> {
        // A synced thread can need an exact contact lookup even before its
        // ID arrives in the inventory. Names alone do not add membership.
        directory.identities.union(knownConversationIDs())
    }

    func pendingDirectoryNames(excluding attempted: Set<String>, prioritizing priority: [String] = [],
                               singleOnly: Set<String> = []) -> [String] {
        guard source == nil, isOpen else { return [] }
        let directory = snapshot.directory ?? .init()
        let knownPeers = directoryNamePeers(directory)
        func eligible(_ id: String) -> Bool {
            !attempted.contains(id) && eligibleDirectoryName(id, in: directory, knownPeers: knownPeers)
        }
        // Visible rows use the exact single-contact lookup, like manual
        // refresh. Fall back to small batches for the rest of the inventory.
        if let peer = priority.first(where: eligible) { return [peer] }
        if let peer = singleOnly.sorted().first(where: eligible) { return [peer] }
        let candidates = knownPeers.sorted().lazy.filter(eligible)
        guard let first = candidates.first else { return [] }
        guard !first.hasSuffix("@openim") else { return [first] }
        let second = candidates.dropFirst().first { !$0.hasSuffix("@openim") }
        return [first] + (second.map { [$0] } ?? [])
    }

    func rememberDirectoryNames(_ rows: [ContactProfile], requested: [String]) -> Bool {
        let peers = Set(requested)
        guard source == nil, isOpen,
              (1...2).contains(peers.count), requested.count == peers.count,
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ peers.contains($0.id) && $0.hasValidNames }) else { return false }
        var directory = snapshot.directory ?? .init()
        let knownPeers = directoryNamePeers(directory)
        guard peers.allSatisfy({ permitsDirectoryNameLookup($0, knownPeers: knownPeers) }) else { return false }
        var changed = false
        for row in rows where eligibleDirectoryName(row.id, in: directory, knownPeers: knownPeers) {
            let previous = directory.contacts[row.id]
            var updated = row
            if var previous, previous.preferredName != row.id,
               previous.displayName != previous.alias || previous.remark != nil {
                // A classification-only lookup must not replace a saved name
                // with a sparse business record.
                if previous.remark == row.remark, let value = row.remarkPinyin { previous.remarkPinyin = value }
                if previous.nickname == row.nickname, let value = row.nicknamePinyin { previous.nicknamePinyin = value }
                previous.businessKind = row.businessKind ?? previous.businessKind
                previous.labelIds = row.labelIds ?? previous.labelIds
                previous.pinned = row.pinned ?? previous.pinned
                previous.muted = row.muted ?? previous.muted
                previous.isOpenIM = row.isOpenIM ?? previous.isOpenIM
                previous.corpName = row.corpName ?? previous.corpName
                previous.openIMAppId = row.openIMAppId ?? previous.openIMAppId
                previous.sex = row.sex ?? previous.sex
                previous.customInfo = row.customInfo ?? previous.customInfo
                previous.province = row.province ?? previous.province
                previous.city = row.city ?? previous.city
                previous.country = row.country ?? previous.country
                previous.signature = row.signature ?? previous.signature
                previous.source = row.source ?? previous.source
                previous.contactCreateTime = row.contactCreateTime ?? previous.contactCreateTime
                previous.friendPrivacy = row.friendPrivacy ?? previous.friendPrivacy
                updated = previous
            } else {
                if updated.businessKind == nil {
                    updated.businessKind = previous?.businessKind
                }
                if updated.labelIds == nil {
                    updated.labelIds = previous?.labelIds
                }
                if updated.pinned == nil {
                    updated.pinned = previous?.pinned
                }
                if updated.muted == nil {
                    updated.muted = previous?.muted
                }
                if updated.isOpenIM == nil {
                    updated.isOpenIM = previous?.isOpenIM
                }
                if updated.corpName == nil {
                    updated.corpName = previous?.corpName
                }
                if updated.openIMAppId == nil {
                    updated.openIMAppId = previous?.openIMAppId
                }
                if updated.sex == nil {
                    updated.sex = previous?.sex
                }
                if updated.customInfo == nil {
                    updated.customInfo = previous?.customInfo
                }
                if updated.province == nil {
                    updated.province = previous?.province
                }
                if updated.city == nil {
                    updated.city = previous?.city
                }
                if updated.country == nil {
                    updated.country = previous?.country
                }
                if updated.signature == nil {
                    updated.signature = previous?.signature
                }
                if updated.source == nil {
                    updated.source = previous?.source
                }
                if updated.contactCreateTime == nil {
                    updated.contactCreateTime = previous?.contactCreateTime
                }
                if updated.friendPrivacy == nil {
                    updated.friendPrivacy = previous?.friendPrivacy
                }
            }
            if previous != updated {
                directory.contacts[row.id] = updated
                changed = true
            }
        }
        return !changed || edit { $0.directory = directory }
    }

    func roster(for room: String) -> GroupRoster? {
        if let roster = snapshot.directory?.rosters[room] {
            if snapshot.directory?.rosterRefreshVersions?[room] != nil {
                let names = roster.members.map { GroupMember(id: $0.id, displayName: $0.displayName, nickname: $0.nickname, displaysNickname: $0.displaysNickname) }
                return .init(room: room, version: roster.version, complete: false, members: names)
            }
            return roster
        }
        guard source != nil, room == "demo_book@chatroom" else { return nil }
        return .init(room: room, version: 1, complete: true, members: [
            .init(id: "demo_lin", displayName: "林一", role: .owner),
            .init(id: "demo_yu", displayName: "小雨", role: .admin),
            .init(id: "demo_self", displayName: "我"),
        ])
    }

    @discardableResult
    func rememberContact(_ contact: ContactProfile, requested: String) -> Bool {
        guard source == nil, isKnownIdentity(requested), contact.id == requested else { return false }
        return edit { state in
            var directory = state.directory ?? .init()
            var updated = contact
            if let previous = directory.contacts[requested] {
                if updated.businessKind == nil { updated.businessKind = previous.businessKind }
                if updated.labelIds == nil { updated.labelIds = previous.labelIds }
                if updated.pinned == nil { updated.pinned = previous.pinned }
                if updated.muted == nil { updated.muted = previous.muted }
                if updated.isOpenIM == nil { updated.isOpenIM = previous.isOpenIM }
                if updated.corpName == nil { updated.corpName = previous.corpName }
                if updated.openIMAppId == nil { updated.openIMAppId = previous.openIMAppId }
                if updated.sex == nil { updated.sex = previous.sex }
                if updated.customInfo == nil { updated.customInfo = previous.customInfo }
                if updated.province == nil { updated.province = previous.province }
                if updated.city == nil { updated.city = previous.city }
                if updated.country == nil { updated.country = previous.country }
                if updated.signature == nil { updated.signature = previous.signature }
                if updated.source == nil { updated.source = previous.source }
                if updated.contactCreateTime == nil { updated.contactCreateTime = previous.contactCreateTime }
                if updated.friendPrivacy == nil { updated.friendPrivacy = previous.friendPrivacy }
            }
            directory.contacts[requested] = updated
            state.directory = directory
        }
    }

    func mutualGroups(with peer: String) -> [Chat] {
        guard let rosters = snapshot.directory?.rosters else { return [] }
        return rosters.values
            .filter { roster in
                !isGroupDeparted(roster.room) &&
                    roster.members.contains(where: { $0.id == peer })
            }
            .map { describe($0.room) }
            .sortedByDirectoryKey(directorySortKey)
    }

    @discardableResult
    func rememberOpenIMContacts(_ rows: [ContactProfile]) -> Bool {
        guard source == nil, isOpen else { return false }
        let validRows = rows.filter { $0.id.hasSuffix("@openim") && $0.hasValidNames }
        guard !validRows.isEmpty else { return false }
        return edit { state in
            var directory = state.directory ?? .init()
            for row in validRows {
                directory.identities.insert(row.id)
                directory.removedContacts?.remove(row.id)
                var updated = row
                if let previous = directory.contacts[row.id] {
                    if updated.businessKind == nil { updated.businessKind = previous.businessKind }
                    if updated.labelIds == nil { updated.labelIds = previous.labelIds }
                    if updated.pinned == nil { updated.pinned = previous.pinned }
                    if updated.muted == nil { updated.muted = previous.muted }
                    if updated.isOpenIM == nil { updated.isOpenIM = previous.isOpenIM }
                    if updated.corpName == nil { updated.corpName = previous.corpName }
                    if updated.openIMAppId == nil { updated.openIMAppId = previous.openIMAppId }
                    if updated.sex == nil { updated.sex = previous.sex }
                    if updated.customInfo == nil { updated.customInfo = previous.customInfo }
                }
                directory.contacts[row.id] = updated
            }
            state.directory = directory
        }
    }

    func rememberConversationContacts(_ rows: [ContactProfile], requested: Set<String>,
                                      baseline: [String: ContactProfile] = [:]) -> Bool {
        guard source == nil, isOpen, (1...ConversationMetadataPass.wireLimit).contains(requested.count),
              rows.count <= requested.count, Set(baseline.keys).isSubset(of: requested),
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ requested.contains($0.id) && isKnownIdentity($0.id) &&
                  ConversationCategory.peerFamily($0.id) == 3 && $0.businessKind != nil &&
                  $0.hasValidNames }) else { return false }
        let usable = rows.filter {
            self.needsConversationMetadata($0.id) && snapshot.directory?.contacts[$0.id] == baseline[$0.id]
        }
        if usable.isEmpty { return true }
        return edit { state in
            var directory = state.directory ?? .init()
            for row in usable {
                // This read classifies the conversation; do not replace a
                // saved name, nickname or alias with a sparse business card.
                if var saved = directory.contacts[row.id] {
                    saved.businessKind = row.businessKind
                    directory.contacts[row.id] = saved
                } else if directory.contacts.count < 10_000 {
                    directory.contacts[row.id] = row
                }
            }
            state.directory = directory
        }
    }

    func contactRemarkAttempt(for peer: String) -> ContactRemarkAttempt? {
        snapshot.remarkAttempts?.first { $0.peer == peer }
    }

    @discardableResult
    func observeContactRemark(_ observation: ContactRemarkSnapshot, requested: String) -> Bool {
        guard source == nil, observation.isValid, observation.profile.id == requested,
              isKnownIdentity(requested) else { return false }
        return edit { state in
            var directory = state.directory ?? .init()
            var updated = observation.profile
            if let previous = directory.contacts[requested] {
                if updated.businessKind == nil { updated.businessKind = previous.businessKind }
                if updated.labelIds == nil { updated.labelIds = previous.labelIds }
                if updated.pinned == nil { updated.pinned = previous.pinned }
                if updated.muted == nil { updated.muted = previous.muted }
                if updated.isOpenIM == nil { updated.isOpenIM = previous.isOpenIM }
                if updated.corpName == nil { updated.corpName = previous.corpName }
                if updated.openIMAppId == nil { updated.openIMAppId = previous.openIMAppId }
                if updated.sex == nil { updated.sex = previous.sex }
                if updated.customInfo == nil { updated.customInfo = previous.customInfo }
                if updated.province == nil { updated.province = previous.province }
                if updated.city == nil { updated.city = previous.city }
                if updated.country == nil { updated.country = previous.country }
                if updated.signature == nil { updated.signature = previous.signature }
                if updated.source == nil { updated.source = previous.source }
                if updated.contactCreateTime == nil { updated.contactCreateTime = previous.contactCreateTime }
                if updated.friendPrivacy == nil { updated.friendPrivacy = previous.friendPrivacy }
            }
            directory.contacts[requested] = updated
            state.directory = directory
            state.remarkAttempts?.removeAll {
                $0.peer == requested && $0.desired == observation.remark && !activeRemarks.contains($0.operation)
            }
        }
    }

    func ownsPendingRemark(_ claim: ContactRemarkAttempt) -> Bool {
        source == nil && activeRemarks.contains(claim.operation) && claim.phase == .submitting &&
            isKnownIdentity(claim.peer) && contactRemarkAttempt(for: claim.peer) == claim
    }

    @MainActor
    func updateContactRemark(from baseline: ContactRemarkSnapshot, desired: String,
                             permitted: () -> Bool = { true },
                             using driver: any ContactRemarkDriver) async -> ContactRemarkResult {
        let peer = baseline.profile.id
        guard !Task.isCancelled, permitted(), source == nil, driver.account == boundAccount,
              activeRemarks.isEmpty, baseline.isValid, isKnownIdentity(peer),
              ContactRemarkSnapshot.validRemark(desired), contactRemarkAttempt(for: peer) == nil,
              activePrivacy.isEmpty, contactPrivacyAttempt(for: peer) == nil,
              activeContactRemovals.isEmpty, !isContactRemoved(peer), contactRemovalAttempt(for: peer) == nil
        else { return .init(.notSubmitted) }
        let claim = ContactRemarkAttempt(peer: peer, operation: UUID().uuidString.lowercased(),
                                         expectedVersion: baseline.version, desired: desired, phase: .submitting)
        guard edit({ $0.remarkAttempts = ($0.remarkAttempts ?? []) + [claim] }) else { return .init(.notSubmitted) }
        activeRemarks.insert(claim.operation)
        defer { activeRemarks.remove(claim.operation) }
        let result = await driver.submitContactRemark(claim).checked(for: claim)
        let written = edit { state in
            if let i = state.remarkAttempts?.firstIndex(of: claim) {
                if result.status.requiresReadback {
                    state.remarkAttempts?[i].phase = result.status
                } else {
                    state.remarkAttempts?.remove(at: i)
                }
            }
            if let observation = result.observed {
                var directory = state.directory ?? .init()
                directory.contacts[peer] = observation.profile
                state.directory = directory
            }
        }
        return written ? result : .init(.needsReview)
    }

    func contactPrivacyAttempt(for peer: String) -> ContactPrivacyAttempt? {
        snapshot.privacyAttempts?.first { $0.peer == peer }
    }

    @discardableResult
    func observeContactPrivacy(_ observation: ContactPrivacySnapshot, requested: String) -> Bool {
        guard source == nil, observation.isValid, observation.peer == requested,
              isKnownIdentity(requested) else { return false }
        return edit { state in
            state.privacyAttempts?.removeAll {
                $0.peer == requested && !activePrivacy.contains($0.operation) &&
                    ($0.desired == observation.settings || $0.partialTarget == observation.settings)
            }
        }
    }

    func ownsPendingPrivacy(_ claim: ContactPrivacyAttempt) -> Bool {
        source == nil && activePrivacy.contains(claim.operation) && claim.phase == .submitting &&
            isKnownIdentity(claim.peer) && contactPrivacyAttempt(for: claim.peer) == claim &&
            contactRemarkAttempt(for: claim.peer) == nil
    }

    @MainActor
    func updateContactPrivacy(from baseline: ContactPrivacySnapshot, desired: FriendPrivacy,
                              permitted: () -> Bool = { true },
                              using driver: any ContactPrivacyDriver) async -> ContactPrivacyResult {
        let peer = baseline.peer
        guard !Task.isCancelled, permitted(), source == nil, driver.account == boundAccount,
              activeRemarks.isEmpty, activePrivacy.isEmpty, baseline.isValid, isKnownIdentity(peer),
              contactPrivacyAttempt(for: peer) == nil, contactRemarkAttempt(for: peer) == nil,
              activeContactRemovals.isEmpty, !isContactRemoved(peer), contactRemovalAttempt(for: peer) == nil
        else { return .init(.notSubmitted) }
        let claim = ContactPrivacyAttempt(peer: peer, operation: UUID().uuidString.lowercased(),
                                          expectedVersion: baseline.version, desired: desired, phase: .submitting)
        guard edit({ $0.privacyAttempts = ($0.privacyAttempts ?? []) + [claim] }) else { return .init(.notSubmitted) }
        activePrivacy.insert(claim.operation)
        defer { activePrivacy.remove(claim.operation) }
        let result = await driver.submitContactPrivacy(claim).checked(for: claim)
        let written = edit { state in
            if let i = state.privacyAttempts?.firstIndex(of: claim) {
                if result.status.requiresReadback {
                    state.privacyAttempts?[i].phase = result.status
                    state.privacyAttempts?[i].partialTarget = result.partialTarget
                } else {
                    state.privacyAttempts?.remove(at: i)
                }
            }
        }
        return written ? result : .init(.needsReview)
    }

    func contactRemovalAttempt(for peer: String) -> ContactRemovalAttempt? {
        snapshot.contactRemovalAttempts?.first { $0.peer == peer }
    }

    func reviewedContactRemoval(operation: String) -> ReviewedContactRemovalReceipt? {
        guard hasOpenLiveInbox else { return nil }
        return snapshot.reviewedContactRemovals?.first { $0.operation == operation }
    }

    private static func confirmContactRemoval(_ peer: String, in state: inout InboxSnapshot) {
        var directory = state.directory ?? .init()
        var hidden = directory.removedContacts ?? []
        let newlyRemoved = hidden.insert(peer).inserted
        directory.removedContacts = hidden
        directory.identities.remove(peer)
        state.directory = directory
        if let pending = state.contactRemovalAttempts?.first(where: { $0.peer == peer }),
           let i = state.reviewedContactRemovals?.firstIndex(where: { $0.operation == pending.operation && $0.peer == peer }) {
            state.reviewedContactRemovals?[i].status = .confirmed
        }
        state.contactRemovalAttempts?.removeAll { $0.peer == peer }
        state.privacyAttempts?.removeAll { $0.peer == peer }
        state.remarkAttempts?.removeAll { $0.peer == peer }
        state.threadPreferences?.removeValue(forKey: peer)
        state.unmutedObservedAt?.removeValue(forKey: peer)
        state.threadPreferenceAttempts?.removeAll { $0.thread == peer }
        // Do not touch historical records, unread, pins or saved contact labels.
        if newlyRemoved { state.recordSyncActivity([.init(kind: .contactRemoved)]) }
    }

    @discardableResult
    func observeContactRemoval(_ observation: ContactRemovalSnapshot, requested: String) -> Bool {
        guard source == nil, observation.isValid, observation.peer == requested,
              isKnownIdentity(requested), observation.peer != boundAccount else { return false }
        return edit { state in
            if let pending = state.contactRemovalAttempts?.first(where: { $0.peer == requested }) {
                if !observation.member && !activeContactRemovals.contains(pending.operation) {
                    Self.confirmContactRemoval(requested, in: &state)
                }
            } else if observation.member, state.directory?.removedContacts?.contains(requested) == true {
                state.directory?.removedContacts?.remove(requested)
                state.directory?.identities.insert(requested)
            }
        }
    }

    /// Commit the independent cursor only with its related metadata and queue.
    /// No write or replay of an old contact record is performed by this path.
    @discardableResult
    func applyContactChanges(_ page: ContactChangePage, since baseline: InboxSnapshot) -> Bool {
        guard source == nil, isOpen, snapshot == baseline, page.events.count <= 1_024,
              page.deferred.count <= 256,
              page.deferred.reduce(0, { $0 + $1.payload.count }) <= 256 * 1024,
              page.events.allSatisfy({ event in
                  ContactChangeCheckpoint.validTarget(event.peer, own: boundAccount) &&
                      (event.kind != .remove || ContactRemarkSnapshot.validPeer(event.peer))
              }) else { return false }
        var checkpoint = snapshot.contactChanges ?? .init()
        guard !page.more || (!page.cursor.isEmpty && page.cursor != checkpoint.cursor) else { return false }
        checkpoint.cursor = page.cursor
        checkpoint.more = page.more
        var retained = Set(checkpoint.deferred)
        for command in page.deferred where retained.insert(command).inserted {
            checkpoint.deferred.append(command)
        }
        var next = snapshot
        for event in page.events {
            switch event.kind {
            case .lookup:
                checkpoint.pending.insert(event.peer)
                if GroupCreationDraft.validRoom(event.peer) {
                    next.unmutedObservedAt?.removeValue(forKey: event.peer)
                }
            case .remove:
                checkpoint.pending.remove(event.peer)
                Self.confirmContactRemoval(event.peer, in: &next)
            }
        }
        guard checkpoint.valid(own: boundAccount) else { return false }
        next.contactChanges = checkpoint
        do {
            try Self.applyGroupHints(page.rosterVersions, page.announcementVersions, to: &next,
                                     threads: next.messages.map(\.threadID))
            if next != snapshot { try commit(next) }
            return true
        } catch { return false }
    }

    @discardableResult
    func applyContactChangeObservation(
        _ row: ContactChangeObservation, peer: String, since baseline: InboxSnapshot
    ) -> Bool {
        guard source == nil, isOpen, snapshot == baseline,
              snapshot.contactChanges?.pending.contains(peer) == true,
              row.valid(peer: peer, own: boundAccount) else { return false }
        return edit { state in
            var directory = state.directory ?? .init()
            let before = directory
            let beforePreference = state.threadPreferences?[peer]
            if row.member == true && state.contactRemovalAttempts?.contains(where: { $0.peer == peer }) != true {
                directory.identities.insert(peer)
                // A sparse ModContact can never undo a deletion. Only this
                // exact, confirmed membership read can restore visibility.
                directory.removedContacts?.remove(peer)
            }
            if row.member == true || isKnownIdentity(peer) {
                var mergedProfile = row.profile
                if let preferences = row.preferences {
                    if let p = preferences.pinned { mergedProfile.pinned = p }
                    if let m = preferences.muted { mergedProfile.muted = m }
                }
                directory.contacts[peer] = mergedProfile
                state.directory = directory
            }
            if let preferences = row.preferences, directory.removedContacts?.contains(peer) != true,
               directory.departedRooms?.contains(peer) != true,
               (!GroupCreationDraft.validRoom(peer) || canMessageIdentity(peer)),
               activeThreadPreference?.thread != peer {
                var saved = state.threadPreferences ?? [:]
                saved[peer] = preferences
                state.threadPreferences = saved
                state.recordNotificationPreference(preferences)
                if activeThreadPreference?.thread != peer {
                    state.threadPreferenceAttempts?.removeAll { $0.thread == peer && preferences.matches($0) }
                }
            }
            state.contactChanges?.pending.remove(peer)
            let after = state.directory
            if before.contacts[peer] != after?.contacts[peer] ||
                before.identities.contains(peer) != (after?.identities.contains(peer) ?? false) ||
                before.removedContacts?.contains(peer) != after?.removedContacts?.contains(peer) ||
                beforePreference != state.threadPreferences?[peer] {
                let group = GroupCreationDraft.validRoom(peer)
                state.recordSyncActivity([.init(kind: group ? .groupUpdated : .contactUpdated,
                                                thread: group ? peer : nil)])
            }
        }
    }

    func ownsPendingRemoval(_ attempt: ContactRemovalAttempt) -> Bool {
        source == nil && activeContactRemovals.contains(attempt.operation) && attempt.phase == .submitting &&
            isKnownIdentity(attempt.peer) && !isContactRemoved(attempt.peer) &&
            contactRemovalAttempt(for: attempt.peer) == attempt && contactPrivacyAttempt(for: attempt.peer) == nil &&
            contactRemarkAttempt(for: attempt.peer) == nil
    }

    @MainActor
    func removeContact(from baseline: ContactRemovalSnapshot, reviewedOperation: String? = nil,
                       using driver: any ContactRemovalDriver) async -> ContactRemovalResult {
        let peer = baseline.peer
        guard !Task.isCancelled, source == nil, driver.account == boundAccount,
              baseline.isValid, baseline.member, peer != boundAccount, isKnownIdentity(peer),
              !isContactRemoved(peer), contactRemovalAttempt(for: peer) == nil,
              activeContactRemovals.isEmpty, activeRemarks.isEmpty, activePrivacy.isEmpty,
              contactRemarkAttempt(for: peer) == nil, contactPrivacyAttempt(for: peer) == nil
        else { return .init(.notSubmitted) }
        if let reviewedOperation {
            guard TextDelivery.protocolID(for: reviewedOperation) != 0,
                  (snapshot.reviewedContactRemovals?.count ?? 0) < 512,
                  reviewedContactRemoval(operation: reviewedOperation) == nil,
                  !((snapshot.contactRemovalAttempts ?? []).contains { $0.operation == reviewedOperation })
            else { return .init(.notSubmitted) }
        }
        let attempt = ContactRemovalAttempt(peer: peer, operation: reviewedOperation ?? UUID().uuidString.lowercased(),
                                            expectedVersion: baseline.version, phase: .submitting)
        guard edit({ state in
            state.contactRemovalAttempts = (state.contactRemovalAttempts ?? []) + [attempt]
            if reviewedOperation != nil {
                state.reviewedContactRemovals = (state.reviewedContactRemovals ?? []) + [
                    .init(peer: peer, operation: attempt.operation, status: .submitting),
                ]
            }
        })
        else { return .init(.notSubmitted) }
        activeContactRemovals.insert(attempt.operation)
        defer { activeContactRemovals.remove(attempt.operation) }
        let result = await driver.submitContactRemoval(attempt).checked(for: attempt)
        if isContactRemoved(peer) { return .init(.confirmed) }
        let written = edit { state in
            guard let i = state.contactRemovalAttempts?.firstIndex(of: attempt) else { return }
            if let reviewed = state.reviewedContactRemovals?.firstIndex(where: { $0.operation == attempt.operation }) {
                state.reviewedContactRemovals?[reviewed].status = result.status
            }
            if result.status == .confirmed {
                Self.confirmContactRemoval(peer, in: &state)
            } else if result.status.requiresReadback {
                state.contactRemovalAttempts?[i].phase = result.status
            } else {
                state.contactRemovalAttempts?.remove(at: i)
            }
        }
        return written ? result : .init(.needsReview)
    }

    /// A chat or an observed room member is not proof of a saved direct contact.
    func isSavedGroupCandidate(_ peer: String) -> Bool {
        !peer.contains("@") && isCachedOrdinaryContact(peer) && contactRemovalAttempt(for: peer) == nil
    }

    func groupCreationCandidates(_ query: String = "") -> [Chat] {
        directoryMatches(query).filter { isSavedGroupCandidate($0.id) }
    }

    func isGroupCreationHeld(_ draft: GroupCreationDraft) -> Bool {
        snapshot.pendingGroupCreations?.contains { $0.draft.memberKey == draft.memberKey } ?? false
    }

    var unresolvedGroupCreations: [GroupCreationAttempt] { snapshot.pendingGroupCreations ?? [] }

    func ownsPendingGroupCreation(_ attempt: GroupCreationAttempt) -> Bool {
        source == nil && creatingGroup && snapshot.pendingGroupCreations?.contains(attempt) == true &&
            attempt.draft.members.allSatisfy(canMessageIdentity)
    }

    enum MCPGroupCreationReceipt {
        case absent, conflict, recorded(GroupCreationStatus)
    }

    func mcpGroupCreationReceipt(operation: String, draft: GroupCreationDraft) -> MCPGroupCreationReceipt {
        guard hasOpenLiveInbox, draft.isValid(own: boundAccount) else { return .conflict }
        guard let row = snapshot.reviewedGroupCreations?.first(where: { $0.operation == operation }) else { return .absent }
        return row.fingerprint == ReviewedGroupCreation.fingerprint(draft) ? .recorded(row.status) : .conflict
    }

    @MainActor
    func createGroup(_ draft: GroupCreationDraft,
                     reviewedOperation: String? = nil, permitted: () -> Bool = { true },
                     using driver: any GroupCreationDriver) async -> GroupCreationResult {
        guard !Task.isCancelled, permitted(), source == nil, driver.account == boundAccount, !creatingGroup,
              draft.isValid(own: boundAccount), draft.members.allSatisfy(isSavedGroupCandidate),
              (snapshot.pendingGroupCreations?.count ?? 0) < 128,
              (snapshot.directory?.createdRooms?.count ?? 0) < 10_000,
              activeContactRemovals.isEmpty, !isGroupCreationHeld(draft)
        else { return .init(.notSubmitted) }
        let attempt = GroupCreationAttempt(operation: reviewedOperation ?? UUID().uuidString.lowercased(), draft: draft)
        let reviewed: ReviewedGroupCreation?
        if let reviewedOperation {
            let candidate = ReviewedGroupCreation(operation: reviewedOperation, fingerprint: ReviewedGroupCreation.fingerprint(draft),
                                                   status: .needsReview)
            guard candidate.isValid, (snapshot.reviewedGroupCreations?.count ?? 0) < 512,
                  case .absent = mcpGroupCreationReceipt(operation: reviewedOperation, draft: draft)
            else { return .init(.notSubmitted) }
            reviewed = candidate
        } else { reviewed = nil }
        guard edit({ state in
            state.pendingGroupCreations = (state.pendingGroupCreations ?? []) + [attempt]
            if let reviewed { state.reviewedGroupCreations = (state.reviewedGroupCreations ?? []) + [reviewed] }
        })
        else { return .init(.notSubmitted) }
        creatingGroup = true
        defer { creatingGroup = false }
        let result = await driver.submitGroupCreation(attempt).checked(for: attempt)
        guard result.status != .needsReview else { return result }
        let written = edit { state in
            if result.status == .created, let room = result.roomID {
                var directory = state.directory ?? .init()
                directory.createdRooms = (directory.createdRooms ?? []).union([room])
                directory.departedRooms?.remove(room)
                if let name = result.name, directory.contacts[room] == nil, directory.contacts.count < 10_000 {
                    directory.contacts[room] = .init(id: room, displayName: name)
                }
                state.directory = directory
            }
            if let index = state.reviewedGroupCreations?.firstIndex(where: { $0.operation == attempt.operation }) {
                state.reviewedGroupCreations?[index].status = result.status
            }
            state.pendingGroupCreations?.removeAll { $0.operation == attempt.operation }
        }
        return written ? result : .init(.needsReview)
    }

    func threadPreferences(for id: String) -> ThreadPreferences? {
        snapshot.threadPreferences?[id]
    }

    func pendingThreadPreference(_ id: String) -> ThreadPreferenceAttempt? {
        snapshot.threadPreferenceAttempts?.first { $0.thread == id }
    }

    func ownsThreadPreference(_ attempt: ThreadPreferenceAttempt) -> Bool {
        source == nil && canMessageIdentity(attempt.thread) && activeThreadPreference == attempt &&
            pendingThreadPreference(attempt.thread) == attempt
    }

    @discardableResult
    func rememberThreadPreferences(_ read: ThreadPreferences, requested id: String) -> Bool {
        guard source == nil, canMessageIdentity(id), read.valid(for: id, own: boundAccount) else { return false }
        return edit { state in
            var preferences = state.threadPreferences ?? [:]
            if preferences[id] != nil || preferences.count < 10_000 {
                preferences[id] = read
                state.threadPreferences = preferences
                state.recordNotificationPreference(read)
            }
            if var contact = state.directory?.contacts[id] {
                if let pinned = read.pinned { contact.pinned = pinned }
                if let muted = read.muted { contact.muted = muted }
                state.directory?.contacts[id] = contact
            }
            if activeThreadPreference?.thread != id {
                state.threadPreferenceAttempts?.removeAll { $0.thread == id && read.matches($0) }
            }
        }
    }

    @MainActor
    func changeThreadPreference(_ kind: ThreadPreferenceKind, to value: Bool, from baseline: ThreadPreferences,
                                permitted: () -> Bool = { true },
                                using driver: any ThreadPreferenceDriver) async -> ThreadPreferenceResult {
        let id = baseline.thread
        guard !Task.isCancelled, permitted(), source == nil, driver.account == boundAccount,
              activeThreadPreference == nil, canMessageIdentity(id), baseline.valid(for: id, own: boundAccount),
              baseline.supports(kind), baseline.value(kind) == !value, threadPreferences(for: id) == baseline,
              pendingThreadPreference(id) == nil, (snapshot.threadPreferenceAttempts?.count ?? 0) < 128,
              (snapshot.threadPreferences?.count ?? 0) < 10_000 || snapshot.threadPreferences?[id] != nil
        else { return .init(.notSubmitted) }
        let attempt = ThreadPreferenceAttempt(thread: id, operation: UUID().uuidString.lowercased(),
                                              expectedVersion: baseline.version, kind: kind, value: value,
                                              requireUnfold: baseline.unfolds(kind, to: value))
        guard edit({ $0.threadPreferenceAttempts = ($0.threadPreferenceAttempts ?? []) + [attempt] })
        else { return .init(.notSubmitted) }
        activeThreadPreference = attempt
        defer { activeThreadPreference = nil }
        let result = await driver.submitThreadPreference(attempt).checked(for: attempt, own: boundAccount)
        if pendingThreadPreference(id) != attempt { return .init(.needsReview) }
        let written = edit { state in
            if let observed = result.observed {
                state.threadPreferences?[id] = observed
                state.recordNotificationPreference(observed)
                if observed.pinned == true {
                    state.deletedConversations?.remove(id)
                }
                if var contact = state.directory?.contacts[id] {
                    if let pinned = observed.pinned { contact.pinned = pinned }
                    if let muted = observed.muted { contact.muted = muted }
                    state.directory?.contacts[id] = contact
                }
            }
            if result.status != .needsReview { state.threadPreferenceAttempts?.removeAll { $0 == attempt } }
        }
        return written ? result : .init(.needsReview)
    }

    func pendingGroupEdit(_ room: String) -> GroupEditAttempt? {
        snapshot.groupEditAttempts?.first { $0.change.room == room }
    }

    func ownsPendingGroupEdit(_ attempt: GroupEditAttempt) -> Bool {
        source == nil && activeGroupEdit == attempt && pendingGroupEdit(attempt.change.room) == attempt &&
            isKnownIdentity(attempt.change.room) && snapshot.directory?.rosterRefreshVersions?[attempt.change.room] == nil &&
            (attempt.change.kind != .clearAnnouncement || !groupAnnouncementNeedsRefresh(attempt.change.room)) &&
            (attempt.change.kind != .add || attempt.change.members.allSatisfy(canMessageIdentity))
    }

    private static func applyGroupDeparture(_ room: String, to state: inout InboxSnapshot) {
        var directory = state.directory ?? .init()
        let wasDeparted = directory.departedRooms?.contains(room) == true
        directory.departedRooms = (directory.departedRooms ?? []).union([room])
        directory.identities.remove(room)
        directory.createdRooms?.remove(room)
        directory.rosters.removeValue(forKey: room)
        directory.rosterRefreshVersions?.removeValue(forKey: room)
        directory.groupAnnouncements?.removeValue(forKey: room)
        directory.announcementRefreshVersions?.removeValue(forKey: room)
        state.directory = directory
        state.groupEditAttempts?.removeAll { $0.change.room == room && $0.change.kind == .leave }
        state.threadPreferences?.removeValue(forKey: room)
        state.unmutedObservedAt?.removeValue(forKey: room)
        state.threadPreferenceAttempts?.removeAll { $0.thread == room }
        // Preserve the local transcript, unread state, pinned state and title.
        if !wasDeparted { state.recordSyncActivity([.init(kind: .groupUpdated, thread: room)]) }
    }

    @discardableResult
    func rememberGroupDeparture(requested room: String) -> Bool {
        guard source == nil, GroupCreationDraft.validRoom(room), isKnownIdentity(room), activeGroupEdit == nil,
              isGroupDeparturePending(room) || isGroupDeparted(room) else { return false }
        return edit { Self.applyGroupDeparture(room, to: &$0) }
    }

    private static func applyGroupManagement(_ read: GroupManagementSnapshot, to state: inout InboxSnapshot) {
        var directory = state.directory ?? .init()
        let before = directory
        if directory.departedRooms?.remove(read.room) != nil { directory.identities.insert(read.room) }
        if directory.contacts[read.room] != nil || directory.contacts.count < 10_000 {
            if let name = read.title { directory.contacts[read.room] = .init(id: read.room, displayName: name) }
        }
        if directory.rosters.count < 64 || directory.rosters[read.room] != nil,
           let resolved = read.roster.projectingNames(onto: directory.rosters[read.room]) {
            let existingCount = directory.rosters.reduce(0) { $0 + ($1.key == read.room ? 0 : $1.value.members.count) }
            if existingCount + resolved.members.count <= 20_000 { directory.storeRoster(resolved) }
        }
        if let announcement = read.announcementDetail { directory.storeAnnouncement(announcement) }
        state.directory = directory
        if before.groupAnnouncements?[read.room] != directory.groupAnnouncements?[read.room] ||
            before.contacts[read.room] != directory.contacts[read.room] ||
            before.rosters[read.room] != directory.rosters[read.room] ||
            before.departedRooms?.contains(read.room) != directory.departedRooms?.contains(read.room) {
            state.recordSyncActivity([.init(kind: .groupUpdated, thread: read.room)])
        }
    }

    func groupAnnouncementNeedsRefresh(_ room: String) -> Bool {
        snapshot.directory?.announcementRefreshVersions?[room] != nil
    }

    func groupAnnouncement(_ room: String) -> GroupAnnouncement? {
        guard hasOpenLiveInbox, canReadLocalThread(room), !groupAnnouncementNeedsRefresh(room) else { return nil }
        return snapshot.directory?.groupAnnouncements?[room]
    }

    func canClearGroupAnnouncement(from read: GroupManagementSnapshot) -> Bool {
        guard canReadLocalThread(read.room), !groupAnnouncementNeedsRefresh(read.room) else { return false }
        if let cached = groupAnnouncement(read.room) { return read.announcementDetail == cached }
        return read.announcementDetail == nil
    }

    func rememberGroupAnnouncement(_ value: GroupAnnouncement, requested: String) -> Bool {
        guard hasOpenLiveInbox, value.room == requested, canReadLocalThread(requested),
              var directory = snapshot.directory, directory.acceptsAnnouncement(value) else { return false }
        let changed = directory.groupAnnouncements?[requested] != value
        directory.storeAnnouncement(value)
        return edit { state in
            state.directory = directory
            if changed { state.recordSyncActivity([.init(kind: .groupUpdated, thread: requested)]) }
        }
    }

    @discardableResult
    func rememberGroupManagement(_ read: GroupManagementSnapshot, requested: String) -> Bool {
        guard source == nil, isKnownIdentity(requested), read.valid(for: requested, own: boundAccount),
              snapshot.directory?.acceptsRoster(read.roster) ?? true
        else { return false }
        return edit { state in
            Self.applyGroupManagement(read, to: &state)
            if activeGroupEdit?.change.room != requested {
                let announcementCurrent = state.directory?.announcementRefreshVersions?[requested] == nil &&
                    state.directory?.groupAnnouncements?[requested] == read.announcementDetail
                state.groupEditAttempts?.removeAll { attempt in
                    attempt.change.room == requested && read.matches(attempt.change) &&
                        (attempt.change.kind != .clearAnnouncement || announcementCurrent)
                }
            }
        }
    }

    @MainActor
    func editGroup(_ change: GroupChange, from baseline: GroupManagementSnapshot,
                   permitted: () -> Bool = { true },
                   using driver: any GroupEditDriver) async -> GroupEditResult {
        guard !Task.isCancelled, permitted(), source == nil, activeGroupEdit == nil, driver.account == boundAccount,
              isKnownIdentity(change.room), !isGroupDeparted(change.room), baseline.valid(for: change.room, own: boundAccount),
              baseline.permits(change, own: boundAccount),
              snapshot.directory?.acceptsRoster(baseline.roster) ?? true,
              snapshot.directory?.rosterRefreshVersions?[change.room] == nil,
              change.kind != .clearAnnouncement || canClearGroupAnnouncement(from: baseline),
              pendingGroupEdit(change.room) == nil, (snapshot.groupEditAttempts?.count ?? 0) < 128,
              change.kind != .add || change.members.allSatisfy(isSavedGroupCandidate)
        else { return .init(.notSubmitted) }
        let attempt = GroupEditAttempt(operation: UUID().uuidString.lowercased(),
                                       expectedVersion: baseline.version, change: change)
        guard edit({ $0.groupEditAttempts = ($0.groupEditAttempts ?? []) + [attempt] }) else {
            return .init(.notSubmitted)
        }
        activeGroupEdit = attempt
        defer { activeGroupEdit = nil }
        let result = await driver.submitGroupEdit(attempt).checked(for: attempt, own: boundAccount)
        if let read = result.observed {
            if snapshot.directory?.acceptsRoster(read.roster) == false { return .init(.needsReview) }
            if change.kind == .clearAnnouncement, let detail = read.announcementDetail {
                guard snapshot.directory?.acceptsAnnouncement(detail) == true else { return .init(.needsReview) }
            } else if change.kind == .clearAnnouncement, groupAnnouncementNeedsRefresh(change.room) {
                return .init(.needsReview)
            }
        }
        let written = edit { state in
            if let room = result.departedRoom { Self.applyGroupDeparture(room, to: &state) }
            if let read = result.observed { Self.applyGroupManagement(read, to: &state) }
            if result.status != .needsReview { state.groupEditAttempts?.removeAll { $0 == attempt } }
        }
        return written ? result : .init(.needsReview)
    }

    @discardableResult
    func rememberRoster(_ roster: GroupRoster, requested: String) -> Bool {
        guard source == nil, isKnownIdentity(requested), !isGroupDeparted(requested),
              roster.room == requested, snapshot.directory?.acceptsRoster(roster) ?? true,
              let resolved = roster.projectingNames(onto: snapshot.directory?.rosters[requested]) else { return false }
        return edit { state in
            var directory = state.directory ?? .init()
            directory.storeRoster(resolved)
            state.directory = directory
        }
    }

    @MainActor
    func refreshDirectory(pageLimit: Int = 4, authorized: () -> Bool,
                          fetch: (DirectoryCursor) async throws -> DirectoryPage) async {
        guard source == nil, isOpen, authorized(), directoryStatus != .loading else { return }
        directoryStatus = .loading
        let baseline = snapshot.directory
        var staged = baseline ?? .init()
        if !staged.more { staged.cursor = .init() }
        var visited: Set<DirectoryCursor> = [staged.cursor]
        do {
            // Bound the network work per gesture and resume the saved cursor
            // rather than blocking the screen on the whole account inventory.
            for _ in 0..<min(4, max(1, pageLimit)) {
                let page = try await fetch(staged.cursor)
                try Task.checkCancellation()
                guard authorized() else { directoryStatus = .ready; return }
                guard page.identities.count <= 10_000,
                      page.identities.allSatisfy(DirectoryCache.validID),
                      !page.more || visited.insert(page.cursor).inserted else {
                    throw InboxError.invalidPayload
                }
                staged.identities.formUnion(page.identities.filter { $0 != boundAccount })
                staged.cursor = page.cursor
                staged.more = page.more
                try staged.validate()
                if !page.more { break }
            }
            if !staged.more { staged.lastFullSync = .now }
            guard snapshot.directory == baseline, edit({ $0.directory = staged }) else {
                throw InboxError.conflictingReplay
            }
            directoryStatus = staged.more ? .partial : .updated
        } catch {
            directoryStatus = authorized() ? .failed : .ready
        }
    }

    var syncedMessageCount: Int {
        if let sqliteInbox, let inboxGeneration {
            return (try? sqliteInbox.syncedCount(account: boundAccount, generation: inboxGeneration)) ?? 0
        }
        return snapshot.messages.lazy.filter { !$0.isLocal }.count
    }
    var unreadCount: Int { snapshot.unread.values.reduce(0, +) }
    var hasOpenLiveInbox: Bool { source == nil && isOpen }

    func allowsForegroundRestore(for binding: String) -> Bool {
        hasOpenLiveInbox && AttachedFile.validDigest(binding) && snapshot.foregroundRestoreBinding == binding
    }

    @discardableResult
    func setForegroundRestore(_ enabled: Bool, for binding: String) -> Bool {
        guard hasOpenLiveInbox, AttachedFile.validDigest(binding),
              enabled || snapshot.foregroundRestoreBinding == nil || snapshot.foregroundRestoreBinding == binding
        else { return false }
        return edit { $0.foregroundRestoreBinding = enabled ? binding : nil }
    }

    var homeUnreadBadgeEnabled: Bool { hasOpenLiveInbox && snapshot.homeUnreadBadge == true }

    @discardableResult
    func setHomeUnreadBadge(_ enabled: Bool) -> Bool {
        guard hasOpenLiveInbox else { return false }
        return edit { $0.homeUnreadBadge = enabled ? true : nil }
    }

    var homeUnreadBadgeCount: Int {
        guard homeUnreadBadgeEnabled else { return 0 }
        let accessible = Set(localArchiveThreads().map(\.id))
        return snapshot.unread.reduce(into: 0) { total, item in
            if accessible.contains(item.key) && !isMuted(item.key) { total += item.value }
        }
    }

    var foregroundChatAlertsEnabled: Bool {
        hasOpenLiveInbox && snapshot.foregroundChatAlerts != false
    }

    @discardableResult
    func setForegroundChatAlerts(_ enabled: Bool) -> Bool {
        guard hasOpenLiveInbox else { return false }
        return edit { $0.foregroundChatAlerts = enabled }
    }

    var foregroundChatSoundEnabled: Bool {
        hasOpenLiveInbox && snapshot.foregroundChatSound != false
    }

    @discardableResult
    func setForegroundChatSound(_ enabled: Bool) -> Bool {
        guard hasOpenLiveInbox, !enabled || foregroundChatAlertsEnabled else { return false }
        return edit { $0.foregroundChatSound = enabled }
    }

    func permitsForegroundChatSound(_ key: MessageKey) -> Bool {
        foregroundChatSoundEnabled && foregroundChatAlertTarget(key) != nil
    }

    var foregroundCallSoundEnabled: Bool {
        hasOpenLiveInbox && snapshot.foregroundCallSound == true
    }

    @discardableResult
    func setForegroundCallSound(_ enabled: Bool) -> Bool {
        guard hasOpenLiveInbox else { return false }
        return edit { $0.foregroundCallSound = enabled ? true : nil }
    }

    func permitsForegroundCallSound(_ ringtone: ForegroundCallNotices.Ringtone) -> Bool {
        let thread = ringtone.thread
        guard foregroundCallSoundEnabled, thread != boundAccount, !isMuted(thread),
              pendingThreadPreference(thread) == nil else { return false }
        switch ringtone.key.kind {
        case .direct:
            return ContactRemarkSnapshot.validPeer(thread) && !isContactRemoved(thread) &&
                contactRemovalAttempt(for: thread) == nil
        case .group:
            return knownGroupChat(thread) != nil && canMessageIdentity(thread)
        }
    }

    func observeNotificationReader(_ token: UUID, thread: String) {
        guard hasOpenLiveInbox, canMessageIdentity(thread),
              notificationReaders[token] != nil || notificationReaders.count < 32 else { return }
        notificationReaders[token] = thread
    }

    func removeNotificationReader(_ token: UUID) {
        notificationReaders.removeValue(forKey: token)
    }

    func clearNotificationReaders() { notificationReaders.removeAll() }

    typealias ForegroundChatAlertSkip = MessageAlertSkip
    typealias ForegroundChatAlertDecision = MessageAlertDecision

    private func notificationBlock(for thread: String) -> ForegroundChatAlertSkip? {
        if !foregroundChatAlertsEnabled { return .disabled }
        if thread == boundAccount || !canMessageIdentity(thread) { return .unavailable }
        if isMuted(thread) { return .muted }
        if pendingThreadPreference(thread)?.kind == .mute { return .pendingMute }
        if notificationReaders.values.contains(thread) { return .reading }
        // A directory lookup is not itself a mute change. Use the current
        // cached mute preference while unrelated contact fields refresh.
        return nil
    }

    // Evaluate only rows newly committed by the scoped receive. A real
    // incoming row, not the reason the sync started, drives the reminder.
    func foregroundChatAlertDecision(excluding known: Set<MessageKey>, since start: Date,
                                     now: Date = .now) -> ForegroundChatAlertDecision? {
        let unread = snapshot.unreadMessageKeys ?? []
        let notBefore = max(start.addingTimeInterval(-2), now.addingTimeInterval(-120))
        return MessageAlertPolicy.decide(recentNoticeRows(since: notBefore).reversed(), start: start, now: now,
                                         unread: unread) { row in
            guard !row.isLocal, !row.isSystemNotice, row.callHistory == nil, !row.outgoing,
                  !known.contains(row.key), !isRecalled(row.serviceKey) else { return nil }
            return (row.key, row.date)
        } blocked: { key in notificationBlock(for: key.threadID) }
    }

    func newestForegroundChatAlert(excluding known: Set<MessageKey>, since start: Date,
                                   now: Date = .now) -> MessageKey? {
        guard foregroundChatAlertsEnabled,
              case .show(let key) = foregroundChatAlertDecision(excluding: known, since: start, now: now) else { return nil }
        return key
    }

    func foregroundChatAlertTarget(_ key: MessageKey) -> (Chat, MessageKey)? {
        guard notificationBlock(for: key.threadID) == nil, snapshot.unreadMessageKeys?.contains(key) == true,
              let row = localReadMessage(key, thread: key.threadID), !row.outgoing, !row.isSystemNotice,
              row.callHistory == nil else { return nil }
        return (describe(key.threadID), key)
    }

    func canReviewForegroundReply(_ key: MessageKey, now: Date = .now) -> Bool {
        // A banner alone does not extend the stricter gate for submitting a reply.
        guard !PrivateThread(account: boundAccount, peer: key.threadID).enabled,
              TextDelivery.validServerID(key.serverOrLocalID),
              pendingThreadPreference(key.threadID) == nil,
              snapshot.contactChanges?.pending.contains(key.threadID) != true,
              snapshot.threadPreferences?[key.threadID]?.muted == false,
              let checked = snapshot.unmutedObservedAt?[key.threadID],
              (0...900).contains(now.timeIntervalSince(checked)) else { return false }
        return foregroundChatAlertTarget(key) != nil
    }

    func reviewForegroundReply(_ key: MessageKey, now: Date = .now,
                               at instant: ContinuousClock.Instant = .now) -> ForegroundReplyReview? {
        guard canReviewForegroundReply(key, now: now) else { return nil }
        return .init(id: UUID(), account: boundAccount, source: key, deadline: instant + .seconds(120))
    }

    func permitsForegroundReply(_ review: ForegroundReplyReview, now: Date = .now,
                                 at instant: ContinuousClock.Instant = .now) -> Bool {
        review.account == boundAccount && instant < review.deadline &&
            canReviewForegroundReply(review.source, now: now)
    }

    func ownsForegroundReply(_ intent: TextSubmission, review: ForegroundReplyReview, now: Date = .now,
                             at instant: ContinuousClock.Instant = .now) -> Bool {
        let key = MessageKey(threadID: review.source.threadID, serverOrLocalID: "local-" + review.operation)
        return permitsForegroundReply(review, now: now, at: instant) &&
            intent.delivery.account == review.account && intent.delivery.operation == review.operation &&
            intent.delivery.recipient == review.source.threadID && intent.confirmedRecipient == review.source.threadID &&
            intent.delivery.phase == .submitting && intent.quote == nil && intent.mentions.isEmpty && !intent.mentionEveryone &&
            activeText.contains(key) &&
            snapshot.messages.contains { $0.key == key && $0.delivery == intent.delivery && $0.body == intent.body }
    }

    /// A quick reply starts one normal, durable text operation. It never
    /// stages an automatic retry, writes a draft, or marks the message read.
    @MainActor
    func submitForegroundReply(_ input: String, review: ForegroundReplyReview,
                               using driver: any TextSubmissionDriver, permitted: () -> Bool,
                               now: Date = .now, at instant: ContinuousClock.Instant = .now) async -> DeliveryPhase? {
        let time = now.timeIntervalSince1970.rounded(.down)
        let id = TextDelivery.protocolID(for: review.operation)
        let recipient = review.source.threadID
        guard !PrivateThread(account: boundAccount, peer: recipient).enabled,
              !Task.isCancelled, permitted(), permitsForegroundReply(review, now: now, at: instant),
              review.account == driver.account, let body = ForegroundReplyReview.body(input),
              (1...Double(UInt32.max)).contains(time), id != 0, canReserveSendSlots(),
              !snapshot.messages.contains(where: { $0.delivery?.clientID == id })
        else { return nil }
        let delivery = TextDelivery(operation: review.operation, clientID: id, createdAt: UInt32(time),
                                    account: boundAccount, recipient: recipient, phase: .submitting)
        let row = ChatMessage(id: "local-" + review.operation, threadID: recipient, body: body, outgoing: true,
                              timestamp: time, delivery: delivery)
        guard edit({ $0.messages.append(row) }) else { return nil }
        guard await deliverPreparedText(row.key, intent: .init(delivery: delivery, body: body, confirmedRecipient: recipient),
                                        using: driver) else { return .needsReview }
        return storedRow(row.key)?.delivery?.phase ?? .needsReview
    }

    var mediaDownloadPolicy: MediaDownloadPolicy { snapshot.mediaDownloadPolicy ?? .init() }

    @discardableResult
    func saveMediaDownloadPolicy(_ policy: MediaDownloadPolicy) -> Bool {
        guard source == nil, policy.isValid else { return false }
        return edit { $0.mediaDownloadPolicy = policy }
    }

    private var syncedMessagesByKey: [MessageKey: ChatMessage] {
        Dictionary(uniqueKeysWithValues: snapshot.messages.lazy.filter { !$0.isLocal }
            .map { ($0.key, $0) })
    }

    private var visibleMessages: [ChatMessage] {
        Self.projectVisible(snapshot.messages, recalled: snapshot.recalled ?? [])
    }

    static func projectVisible(_ rows: [ChatMessage], recalled: Set<MessageKey>) -> [ChatMessage] {
        let synced = Dictionary(uniqueKeysWithValues: rows.lazy.filter { !$0.isLocal }.map { ($0.key, $0) })
        let sparseText = Set(rows.lazy.compactMap { row -> MessageKey? in
            guard row.isLocal, row.outgoing, row.delivery?.phase == .accepted, TextDelivery.canBeQueued(row),
                  !row.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let echo = synced[row.serviceKey], echo.outgoing,
                  echo.isUnsupportedApplicationMessage ||
                    (recalled.contains(echo.serviceKey) && echo == echo.redacted()) ||
                    (TextDelivery.canBeQueued(echo) && echo.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            else { return nil }
            return echo.key
        })
        return rows.filter { message in
            guard message.attachedVoice?.isHiddenStream != true,
                  message.isLocal || !sparseText.contains(message.key) else { return false }
            guard message.delivery?.phase == .accepted, let canonical = synced[message.serviceKey],
                  canonical.outgoing else {
                return true
            }
            if recalled.contains(message.serviceKey) { return sparseText.contains(canonical.key) }
            return !Self.matchesSendProjection(message, canonical)
        }
    }

    /// A receipt alone does not prove the chat contains the send. Use the
    /// same projection rule for bubble deduplication and the task center.
    private static func matchesSendProjection(_ message: ChatMessage, _ canonical: ChatMessage) -> Bool {
        guard message.isLocal, message.outgoing, message.delivery?.phase == .accepted,
              !canonical.isLocal, canonical.outgoing, canonical.key == message.serviceKey,
              canonical.callHistory == nil, !canonical.isSystemNotice else { return false }
        if message.delivery?.forwardBatch?.card == .rich, let sent=message.forwardRich {
            return canonical.forwardRich.map {sent.sameContent($0)} == true
        }
        if message.delivery?.forwardBatch?.card == .contact {
            // The synced card may gain a packet or a friend-request ticket. Neither
            // belongs to the public fields that were reviewed for this send.
            guard let sent = message.attachedContact?.forwardInfo,
                  let card = canonical.attachedContact, let received = card.forwardInfo else { return false }
            return received == sent && received.matches(card)
        }
        if message.delivery?.forwardBatch?.card == .location, let pin = message.attachedLocation {
            return canonical.attachedLocation == pin
        }
        if message.delivery?.forwardBatch?.combinedCard == true || message.delivery?.forwardBatch?.card == .record {
            guard let title = message.attachedForward?.title else { return false }
            return canonical.attachedForward?.title == title
        }
        if message.localPicture == true { return canonical.attachedImage != nil }
        if let file = message.attachedFile {
            return canonical.attachedFile?.name == file.name && canonical.attachedFile?.byteCount == file.byteCount
        }
        if message.attachedVideo != nil { return canonical.attachedVideo != nil }
        if message.attachedVoice != nil { return canonical.attachedVoice != nil }
        if let sticker = message.attachedSticker {
            return canonical.attachedSticker?.digest == sticker.digest
        }
        if let card = message.attachedLink {
            return canonical.attachedLink?.sameSentCard(as: card) == true
        }
        return TextDelivery.canBeQueued(canonical) && canonical.attachedForward == nil &&
            canonical.body == message.body && canonical.quoteServerID == message.quoteServerID
    }

    private(set) var sentMediaRevision = UUID()

    func invalidateSentMediaPreviews() { sentMediaRevision = UUID() }

    private func sentMediaReference(receipt: ChatMessage) -> SentMediaReference? {
        guard hasOpenLiveInbox, receipt.isLocal, receipt.outgoing,
              let delivery = receipt.delivery, delivery.phase == .accepted, delivery.account == boundAccount,
              delivery.recipient == receipt.threadID, delivery.serverID.map(TextDelivery.validServerID) == true,
              canReadLocalThread(receipt.threadID), !isRecalled(receipt.serviceKey) else { return nil }
        let kind: SentMediaReference.Kind
        let name: String
        if receipt.localPicture == true { (kind, name) = (.picture, "photo.jpg") }
        else if receipt.attachedVideo != nil { (kind, name) = (.video, "video.mp4") }
        else if let file = receipt.attachedFile { (kind, name) = (.file, file.name) }
        else if receipt.attachedVoice != nil { (kind, name) = (.voice, "voice.wav") }
        else if receipt.attachedSticker != nil { (kind, name) = (.sticker, "sticker.gif") }
        else { return nil }
        return .init(account: boundAccount, key: receipt.serviceKey, operation: delivery.operation, kind: kind, filename: name)
    }

    func sentMediaReference(for row: ChatMessage, cachedOnly: Bool = false) -> SentMediaReference? {
        guard row.outgoing, row.localPicture == true || row.attachedImage != nil || row.attachedVideo != nil ||
            row.attachedFile != nil || row.attachedVoice != nil || row.attachedSticker != nil else { return nil }
        if row.isLocal { return sentMediaReference(receipt: row) }
        guard !isRecalled(row.key), let receipt = serviceRows(row.key, cachedOnly: cachedOnly).first(where: {
            $0.isLocal && $0.delivery?.phase == .accepted && $0.serviceKey == row.key
        }), Self.matchesSendProjection(receipt, row) else { return nil }
        return sentMediaReference(receipt: receipt)
    }

    func retainedSentMediaSlots() -> [AccountMediaCache.Slot] {
        snapshot.messages.lazy.compactMap { self.sentMediaReference(receipt: $0) }.flatMap { ref in
            ref.kind == .video ? [ref.slot(), ref.slot(poster: true)] : [ref.slot()]
        }
    }

    func permitsSentMedia(_ reference: SentMediaReference, cachedOnly: Bool = false) -> Bool {
        guard reference.account == boundAccount, let receipt = serviceRows(reference.key, cachedOnly: cachedOnly).first(where: {
            $0.threadID == reference.key.threadID && $0.delivery?.operation == reference.operation
        }) else { return false }
        return sentMediaReference(receipt: receipt) == reference
    }

    @MainActor
    private func retainSentMedia(_ source: SentMediaSource?, for key: MessageKey) async {
        guard let source, let row = storedRow(key),
              let ref = sentMediaReference(receipt: row) else { return }
        await source.cache(at: ref)
        if permitsSentMedia(ref) { invalidateSentMediaPreviews() }
        else if isRecalled(ref.key) { await AccountMediaCache.shared.remove(account: ref.account, message: ref.key) }
    }

    static let sendSlotLimit = 500

    /// Settled receipts remain available for recall, task history and
    /// idempotency. They don't occupy slots for work still in the outbox.
    var occupiedSendSlots: Int {
        let local = snapshot.messages.lazy.filter(\.isLocal)
        guard source == nil else { return local.count }
        var occupied = 0
        for row in local {
            switch row.delivery?.phase {
            case .accepted, .rejected, .cancelled:
                continue
            case .notSubmitted:
                // Keep capacity reserved for every part of the active plan,
                // including those whose submission has not begun yet.
                if !reservedVoiceKeys.contains(row.key) { continue }
            default: break
            }
            occupied += 1
        }
        return occupied
    }

    private func canReserveSendSlots(_ count: Int = 1) -> Bool {
        guard isOpen, (1...Self.sendSlotLimit).contains(count),
              sqliteInbox != nil || count <= InboxSnapshot.maxMessages - snapshot.messages.count else { return false }
        let localCount = snapshot.messages.lazy.filter(\.isLocal).count
        if localCount <= Self.sendSlotLimit - count { return true }
        return source == nil && occupiedSendSlots <= Self.sendSlotLimit - count
    }

    var usesIndexedHistory: Bool { sqliteInbox != nil && inboxGeneration != nil }
    var historyStorageRevision: Int64? { inboxGeneration }

    private func overview() -> SQLiteInbox.Summary? {
        guard let sqliteInbox, let inboxGeneration else { return nil }
        if let databaseSummary { return databaseSummary }
        let result = try? sqliteInbox.summaries(account: boundAccount, generation: inboxGeneration)
        databaseSummary = result
        return result
    }

    private func knownConversationIDs() -> Set<String> {
        if usesIndexedHistory { return overview()?.threads ?? [] }
        prepareConversationIndex()
        return Set(conversationIndex?.rows.keys.map { $0 } ?? [])
    }

    @MainActor
    func loadTimeline(_ thread: String, request: SQLiteInbox.WindowRequest) async throws -> SQLiteInbox.Window {
        guard let sqliteInbox else { throw InboxError.invalidSnapshot }
        let account = boundAccount
        var accepted: SQLiteInbox.Window?
        // The read transaction is consistent, but a send/sync can commit
        // between capture and opening it. Distinguish that from view
        // cancellation so a first page is never silently abandoned.
        for attempt in 0..<4 {
            try Task.checkCancellation()
            guard isOpen, canReadLocalThread(thread), let generation = inboxGeneration else {
                throw InboxError.invalidSnapshot
            }
            let revision = timelineRevision(for: thread)
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try sqliteInbox.window(thread: thread, request: request, account: account, generation: generation)
            }
            do {
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard isOpen, canReadLocalThread(thread) else { throw InboxError.invalidSnapshot }
                if revision == timelineRevision(for: thread) {
                    accepted = result
                    break
                }
            } catch InboxError.conflictingReplay {
                try Task.checkCancellation()
                guard inboxGeneration != generation || timelineRevision(for: thread) != revision else {
                    throw InboxError.conflictingReplay
                }
            }
            if attempt < 3 {
                try await Task.sleep(for: .milliseconds(20 << attempt))
            }
        }
        guard let data = accepted else { throw InboxError.conflictingReplay }
        if timelineCachedThread != thread {
            timelineRows = [:]; timelineServices = [:]
            timelineReadBoundaries = [:]
            timelineCachedThread = thread
        }
        if timelineRows.count + data.rowsByKey.count > 1_024 {
            timelineRows.removeAll(keepingCapacity: true)
            timelineServices.removeAll(keepingCapacity: true)
        }
        timelineRows.merge(data.rowsByKey) { _, new in new }
        timelineServices.merge(data.services) { _, new in new }
        if data.didReadBoundary { timelineReadBoundaries[thread] = data.readBoundary }
        return data
    }

    /// Keep quote and receipt lookups for the current presentation window;
    /// evicted rows can be looked up again when that page is read.
    func retainTimelineCache(_ rows: [ChatMessage], in thread: String) {
        guard timelineCachedThread == thread else { return }
        var keys = Set<MessageKey>()
        var serviceKeys = Set<MessageKey>()
        for row in rows {
            keys.insert(row.key)
            if let quote = row.quoteKey {
                keys.insert(quote)
                serviceKeys.insert(quote)
            }
            if row.outgoing { serviceKeys.insert(row.serviceKey) }
        }
        timelineRows = timelineRows.filter { keys.contains($0.key) }
        timelineServices = timelineServices.filter { serviceKeys.contains($0.key) }
    }

    func cachedConversationReadBoundary(_ thread: String) -> ConversationReadBoundary? {
        if usesIndexedHistory { return timelineReadBoundaries[thread] }
        return conversationReadBoundary(thread)
    }

    func timelinePage(_ thread: String, before: ChatMessage? = nil) throws -> SQLiteInbox.Page {
        guard isOpen, canReadLocalThread(thread), let sqliteInbox, let inboxGeneration else {
            throw InboxError.invalidSnapshot
        }
        return try sqliteInbox.page(thread: thread, before: before, account: boundAccount, generation: inboxGeneration)
    }

    func timelineContext(_ key: MessageKey, in thread: String) throws -> (older: Bool, rows: [ChatMessage], newer: Bool) {
        guard let target = timelineTarget(key, in: thread), let sqliteInbox, let inboxGeneration else {
            throw InboxError.invalidSnapshot
        }
        let older = try sqliteInbox.page(thread: thread, before: target, limit: 29, account: boundAccount, generation: inboxGeneration)
        let newer = try sqliteInbox.page(thread: thread, after: target, limit: 30, account: boundAccount, generation: inboxGeneration)
        return (older.hasOlder, older.rows + [target] + newer.rows, newer.hasOlder)
    }

    func timelineNewer(_ thread: String, after: ChatMessage) throws -> SQLiteInbox.Page {
        guard canReadLocalThread(thread), let sqliteInbox, let inboxGeneration else { throw InboxError.invalidSnapshot }
        return try sqliteInbox.page(thread: thread, after: after, account: boundAccount, generation: inboxGeneration)
    }

    func revalidateTimeline(_ rows: [ChatMessage], in thread: String) throws -> [ChatMessage] {
        guard canReadLocalThread(thread), rows.allSatisfy({ $0.threadID == thread }),
              let sqliteInbox, let inboxGeneration else { throw InboxError.invalidSnapshot }
        return try sqliteInbox.visibleRows(rows.map(\.key), account: boundAccount, generation: inboxGeneration)
    }

    private func serviceRows(_ key: MessageKey, cachedOnly: Bool = false) -> [ChatMessage] {
        if let rows = timelineServices[key] { return rows }
        if let sqliteInbox, let inboxGeneration {
            if cachedOnly { return [] }
            return (try? sqliteInbox.serviceRows(key, account: boundAccount, generation: inboxGeneration)) ?? []
        }
        return snapshot.messages.filter { $0.serviceKey == key }
    }

    func timelineTarget(_ key: MessageKey, in thread: String) -> ChatMessage? {
        guard key.threadID == thread, !isRecalled(key), canReadLocalThread(thread),
              let sqliteInbox, let inboxGeneration else { return nil }
        return try? sqliteInbox.visibleRow(key, account: boundAccount, generation: inboxGeneration)
    }

    private func storedRow(_ key: MessageKey, cachedOnly: Bool = false) -> ChatMessage? {
        if let rows = timelineRows[key] { return rows.first }
        if let sqliteInbox, let inboxGeneration {
            if cachedOnly { return nil }
            return try? sqliteInbox.selectedRows([key], account: boundAccount, generation: inboxGeneration).first
        }
        return snapshot.messages.first { $0.key == key }
    }

    func recentNoticeRows(since: Date) -> [ChatMessage] {
        if let sqliteInbox, let inboxGeneration {
            return (try? sqliteInbox.recent(since: since, account: boundAccount, generation: inboxGeneration)) ?? []
        }
        return snapshot.messages
    }

    func pendingCardRows() -> [ChatMessage] {
        if let sqliteInbox, let inboxGeneration {
            return (try? sqliteInbox.pending(2, account: boundAccount, generation: inboxGeneration)) ?? []
        }
        return snapshot.messages.filter { $0.pendingCardPacket != nil }
    }

    /// The inbox list consumes one summary row per thread. Only a chat
    /// which is actually opened needs a sorted history, and those are bounded.
    private func prepareConversationIndex() {
        _ = conversationHistoryRevision
        guard conversationIndex == nil else { return }
        let recalled = snapshot.recalled ?? []
        let rows = Dictionary(grouping: snapshot.messages, by: \.threadID)
        let latest = rows.compactMapValues {
            Self.projectVisible($0, recalled: recalled).max(by: Self.messageBefore)
        }
        conversationIndex = .init(rows: rows, latest: latest)
    }

    private func refreshConversationIndex(from old: InboxSnapshot, rowsChanged: Bool) {
        guard conversationIndex != nil else { return }
        let recalled = snapshot.recalled ?? []
        let oldRecalls = old.recalled ?? []
        var affected = Set<String>()
        if recalled != oldRecalls {
            affected.formUnion(oldRecalls.symmetricDifference(recalled).map(\.threadID))
        }
        if rowsChanged {
            let before = old.messages, after = snapshot.messages
            var prefix = 0
            while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
            if prefix == before.count {
                // Fast path for ordinary incoming batches. No regrouping of
                // other conversations, including their old attachment rows.
                for row in after.dropFirst(prefix) {
                    conversationIndex?.rows[row.threadID, default: []].append(row)
                    affected.insert(row.threadID)
                }
            } else {
                var oldEnd = before.count, newEnd = after.count
                while oldEnd > prefix, newEnd > prefix, before[oldEnd - 1] == after[newEnd - 1] {
                    oldEnd -= 1
                    newEnd -= 1
                }
                var replaced = Set(before[prefix..<oldEnd].map(\.threadID))
                replaced.formUnion(after[prefix..<newEnd].map(\.threadID))
                let grouped = Dictionary(grouping: after.lazy.filter { replaced.contains($0.threadID) }, by: \.threadID)
                for thread in replaced { conversationIndex?.rows[thread] = grouped[thread] }
                affected.formUnion(replaced)
            }
        }
        for thread in affected {
            let rows = conversationIndex?.rows[thread] ?? []
            conversationIndex?.latest[thread] = Self.projectVisible(rows, recalled: recalled).max(by: Self.messageBefore)
            conversationIndex?.ordered.removeValue(forKey: thread)
        }
        conversationIndex?.used.removeAll(where: affected.contains)
    }

    func history(_ id: String) -> [ChatMessage] {
        prepareConversationIndex()
        if let cached = conversationIndex?.ordered[id] {
            conversationIndex?.used.removeAll(where: { $0 == id })
            conversationIndex?.used.append(id)
            return cached
        }
        guard let rows = conversationIndex?.rows[id] else { return [] }
        let sorted = Self.projectVisible(rows, recalled: snapshot.recalled ?? []).sorted(by: Self.messageBefore)
        if let first = conversationIndex?.used.first, conversationIndex?.used.count == 8 {
            conversationIndex?.ordered.removeValue(forKey: first)
            conversationIndex?.used.removeFirst()
        }
        conversationIndex?.ordered[id] = sorted
        conversationIndex?.used.append(id)
        return sorted
    }

    private var readingPositionsDisk: DiskInbox? {
        guard let inbox = disk as? DiskInbox else { return nil }
        return .init(url: inbox.url.deletingPathExtension().appendingPathExtension("reading-positions-v1.json"))
    }

    private func indexedReadingPosition(_ thread: String, database: SQLiteInbox, legacy: DiskInbox) throws -> MessageKey? {
        var saved = try database.localRecords(boundAccount, .reading, key: thread)
        if saved == nil {
            let positions = try ConversationReadingPositions.load(account: boundAccount, from: legacy)
            let rows = try positions.keys.reversed().map {
                try SQLiteInbox.LocalRecord(key: $0.threadID, record: $0)
            }
            try database.importLocalRecords(boundAccount, .reading, rows: rows)
            saved = try database.localRecords(boundAccount, .reading, key: thread)
        }
        guard let row = saved?.first else { return nil }
        let key = try JSONDecoder().decode(MessageKey.self, from: row.value)
        guard row.key == thread, key.threadID == thread, ConversationReadingPositions.valid(key)
        else { throw InboxError.invalidSnapshot }
        return key
    }

    func conversationReadingAnchor(in thread: String, history: [ChatMessage]) -> MessageKey? {
        guard isOpen, let disk = readingPositionsDisk else { return nil }
        let recalled = snapshot.recalled ?? []
        if let sqliteInbox {
            guard let key = try? indexedReadingPosition(thread, database: sqliteInbox, legacy: disk),
                  !recalled.contains(key),
                  history.contains(where: { $0.key == key && !$0.isLocal && !recalled.contains($0.serviceKey) })
            else { return nil }
            return key
        }
        return (try? ConversationReadingPositions.load(account: boundAccount, from: disk))?
            .anchor(for: thread, in: history, recalled: recalled)
    }

    func rememberConversationReadingAnchor(_ key: MessageKey?, in thread: String) {
        guard isOpen, let disk = readingPositionsDisk else { return }
        if let key {
            guard key.threadID == thread, ConversationReadingPositions.valid(key),
                  storedRow(key).map(isLocalReadRecord) == true else { return }
        }
        if let sqliteInbox {
            do {
                let previous = try indexedReadingPosition(thread, database: sqliteInbox, legacy: disk)
                guard previous != key else { return }
                try sqliteInbox.saveReadingPosition(boundAccount, thread: thread, key: key,
                                                    limit: ConversationReadingPositions.limit)
            } catch { return }
            return
        }
        guard var positions = try? ConversationReadingPositions.load(account: boundAccount, from: disk) else { return }
        let previous = positions
        positions.remember(key, for: thread)
        if positions != previous { try? positions.save(to: disk) }
    }

    func conversationGallery(in thread: String, allowChannels: Bool) -> [ConversationMediaEntry] {
        guard isOpen else { return [] }
        let recalls = snapshot.recalled ?? []
        return history(thread).compactMap {
            ConversationMediaEntry(row: $0, thread: thread, recalled: recalls, allowChannels: allowChannels)
        }
    }

    func conversationGalleryEntry(for key: MessageKey, in thread: String,
                                  allowChannels: Bool) -> ConversationMediaEntry? {
        guard isOpen, key.threadID == thread,
              let row = storedRow(key) else { return nil }
        return ConversationMediaEntry(row: row, thread: thread, recalled: snapshot.recalled ?? [],
                                      allowChannels: allowChannels)
    }

    func canReadLocalThread(_ thread: String) -> Bool {
        isOpen && canMessageIdentity(thread) && thread != boundAccount
    }

    func localCallChat(_ thread: String) -> Chat? {
        guard hasOpenLiveInbox, canReadLocalThread(thread) else { return nil }
        if let group = knownGroupChat(thread) { return group }
        return isCachedOrdinaryContact(thread) ? describe(thread) : nil
    }

    func localConversationDisplayName(_ thread: String) -> String {
        canReadLocalThread(thread) ? currentTitle(describe(thread)) : thread
    }

    func isLocalReadRecord(_ row: ChatMessage) -> Bool {
        // Read committed, actually synchronized records, not drafts or
        // provisional outbox rows. A service recall immediately hides them.
        !row.isLocal && !isRecalled(row.serviceKey)
    }

    func localReadMessage(_ key: MessageKey, thread: String, cachedOnly: Bool = false) -> ChatMessage? {
        guard key.threadID == thread, canReadLocalThread(thread) else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap { isLocalReadRecord($0) ? $0 : nil }
    }

    func localArchiveThreads() -> [Chat] {
        guard isOpen else { return [] }
        let hidden = localArchiveHiddenThreads()
        return chats.filter { !hidden.contains($0.id) }
    }

    private func localArchiveHiddenThreads() -> Set<String> {
        var hidden = snapshot.directory?.removedContacts ?? []
        hidden.formUnion(snapshot.directory?.departedRooms ?? [])
        hidden.formUnion((snapshot.contactRemovalAttempts ?? []).lazy.map(\.peer))
        hidden.formUnion((snapshot.groupEditAttempts ?? []).lazy.filter { $0.change.kind == .leave }.map { $0.change.room })
        hidden.insert(boundAccount)
        return hidden
    }

    func localMentionCandidates() -> LocalMentionIndex? {
        guard isOpen else { return nil }
        if let mentionIndex { return mentionIndex }
        let index = LocalMentionIndex(rows: snapshot.messages, account: boundAccount)
        mentionIndex = index
        return index
    }

    func localMentionThreads(in indexedRooms: Set<String>, scopedTo scope: Set<String>?) -> [String: Chat] {
        guard isOpen else { return [:] }
        let rooms = (scope.map { indexedRooms.intersection($0) } ?? indexedRooms)
            .subtracting(localArchiveHiddenThreads())
        return Dictionary(uniqueKeysWithValues: rooms.map { id in
            (id, (source == nil ? nil : knownChats.first { $0.id == id }) ?? describe(id))
        })
    }

    func localArchiveRows(in threads: Set<String>) -> [ChatMessage] {
        guard isOpen else { return [] }
        return snapshot.messages.filter { threads.contains($0.threadID) && isLocalReadRecord($0) }
    }

    func reviewLocalMentionBackfill() -> LocalMentionBackfill.Review? {
        guard hasOpenLiveInbox else { return nil }
        let rooms = Set(localArchiveThreads().lazy.filter(\.group).map(\.id))
        let rows = localArchiveRows(in: rooms)
        let sources = rows.lazy.filter { $0.mentionIDs == nil }.compactMap(LocalMentionBackfill.Source.init)
        guard !sources.isEmpty else { return nil }
        return .init(account: boundAccount, sources: Array(sources))
    }

    @MainActor
    func backfillLocalMentions(_ review: LocalMentionBackfill.Review,
                               permitted: () -> Bool) async -> LocalMentionBackfill.Result {
        guard hasOpenLiveInbox, review.account == boundAccount, permitted(), !Task.isCancelled,
              reviewLocalMentionBackfill()?.sources == review.sources else { return .changed }
        let worker = Task.detached(priority: .utility) { try LocalMentionBackfill.recover(review) }
        let recovered: [MessageKey: [String]]
        do {
            recovered = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } catch {
            return !permitted() || Task.isCancelled ? .changed : .invalidSource
        }
        guard hasOpenLiveInbox, review.account == boundAccount, permitted(), !Task.isCancelled
        else { return .changed }
        guard !recovered.isEmpty else { return .unchanged }

        let evidence = Dictionary(uniqueKeysWithValues: review.sources.lazy.filter { recovered[$0.key] != nil }
            .map { ($0.key, $0) })
        let rooms = Set(localArchiveThreads().lazy.filter(\.group).map(\.id))
        var next = snapshot
        var count = 0
        for i in next.messages.indices {
            let row = next.messages[i]
            guard let ids = recovered[row.key], let original = evidence[row.key], rooms.contains(row.threadID),
                  row.mentionIDs == nil, isLocalReadRecord(row), LocalMentionBackfill.Source(row) == original
            else { continue }
            next.messages[i].mentionIDs = ids
            count += 1
        }
        guard count > 0 else { return .unchanged }
        // Do not mark read, advance the cursor or emit remote sync events for
        // metadata reconstructed from already committed local messages.
        do { try commit(next); return .applied(count) }
        catch { return .storageUnavailable }
    }

    func matchesArchiveThread(_ chat: Chat, query: PeerSearchQuery) -> Bool {
        return query.isEmpty || matchesIdentity(chat, query: query)
    }

    // Search destinations are exact visible rows, never a similarly named
    // conversation, recalled body or another thread's copy of a server ID.
    func searchAnchor(_ key: MessageKey, in thread: String, history: [ChatMessage]) -> MessageKey? {
        guard key.threadID == thread,
              let row = history.first(where: { $0.key == key }),
              !isRecalled(row.serviceKey) else { return nil }
        return row.key
    }

    static func messageBefore(_ first: ChatMessage, _ second: ChatMessage) -> Bool {
        if first.timestamp != second.timestamp { return first.timestamp < second.timestamp }
        let left = first.attachedVoice?.localPart
        let right = second.attachedVoice?.localPart
        return (left?.sequence.uuidString ?? first.id, left?.index ?? 0, first.id)
            < (right?.sequence.uuidString ?? second.id, right?.index ?? 0, second.id)
    }

    enum QuotePreview: Equatable {
        case available(String, String)
        case embedded(EmbeddedQuoteExcerpt, localID: String?)
        case recalled, missing, unverified
    }

    struct QuoteContext {
        enum State: String { case embedded, retained, recalled, missing, unverified }
        let state: State
        var excerpt: EmbeddedQuoteExcerpt?
        var original: ChatMessage?
    }

    private func localQuoteOriginal(_ key: MessageKey, thread: String, cachedOnly: Bool = false) -> ChatMessage? {
        if let synced = localReadMessage(key, thread: thread, cachedOnly: cachedOnly) {
            return synced
        }
        guard key.threadID == thread, canReadLocalThread(thread), !isRecalled(key) else { return nil }
        return serviceRows(key, cachedOnly: cachedOnly).first { row in
            row.threadID == thread && row.isLocal && row.outgoing
                && row.delivery?.phase == .accepted
                && row.serviceKey == key
                && !isRecalled(row.serviceKey)
        }
    }

    func quoteContext(for message: ChatMessage, cachedOnly: Bool = false) -> QuoteContext? {
        guard let target = message.quoteKey, canReadLocalThread(message.threadID),
              !isRecalled(message.serviceKey) else { return nil }
        if isRecalled(target) { return .init(state: .recalled) }
        if snapshot.quoteBlockedThreads?.contains(target.threadID) == true { return .init(state: .unverified) }
        let original = localQuoteOriginal(target, thread: message.threadID, cachedOnly: cachedOnly)
        if let excerpt = message.embeddedQuote, excerpt.isValid {
            return .init(state: .embedded, excerpt: excerpt, original: original)
        }
        return .init(state: original == nil ? .missing : .retained, original: original)
    }

    func quotedMedia(for parent: MessageKey, cachedOnly: Bool = false) -> EmbeddedQuoteExcerpt? {
        guard let row = localReadMessage(parent, thread: parent.threadID, cachedOnly: cachedOnly),
              let context = quoteContext(for: row, cachedOnly: cachedOnly), context.state == .embedded,
              let excerpt = context.excerpt, excerpt.mediaBytes > 0 else { return nil }
        return excerpt
    }

    func preview(for message: ChatMessage, cachedOnly: Bool = false) -> QuotePreview? {
        guard let context = quoteContext(for: message, cachedOnly: cachedOnly) else { return nil }
        switch context.state {
        case .recalled: return .recalled
        case .unverified: return .unverified
        case .missing: return .missing
        case .embedded:
            if let excerpt = context.excerpt { return .embedded(excerpt, localID: context.original?.id) }
            return .missing
        case .retained:
            guard let original = context.original else { return .missing }
            return .available(original.id, displayBody(original))
        }
    }

    /// Display only: opening a profile never creates a contact or admits a message.
    func profileForMember(_ id: String, in room: String) -> Chat? {
        guard !isGroupDeparted(room), !isGroupDeparturePending(room), let roster = roster(for: room), roster.complete,
              roster.members.contains(where: { $0.id == boundAccount }),
              id != boundAccount, !isContactRemoved(id), contactRemovalAttempt(for: id) == nil,
              ConversationCategory.classify(id, business: snapshot.directory?.contacts[id]?.businessKind) == .direct,
              let member = roster.members.first(where: { $0.id == id }) else { return nil }
        return Chat(id: id, title: member.displayName, symbol: "person.fill", tint: 0, group: false)
    }

    func profileForIncomingAvatar(_ message: ChatMessage, in chat: Chat) -> Chat? {
        guard message.threadID == chat.id, !message.outgoing, !message.isSystemNotice else { return nil }
        if chat.group {
            guard let sender = message.groupSenderID else { return nil }
            return profileForMember(sender, in: chat.id)
        }
        guard chat.id != boundAccount, !chat.isFileTransfer, !isContactRemoved(chat.id),
              contactRemovalAttempt(for: chat.id) == nil,
              ConversationCategory.classify(chat.id, business: snapshot.directory?.contacts[chat.id]?.businessKind) == .direct else { return nil }
        return chat
    }

    func verifiedSender(_ message: ChatMessage) -> GroupMember? {
        guard let id = message.groupSenderID, id != boundAccount, !message.outgoing else { return nil }
        if let cached = rosterMemberIndex[message.threadID] {
            return cached.hasSelf ? cached.byID[id] : nil
        }
        guard let group = roster(for: message.threadID), group.complete else { return nil }
        var hasSelf = false
        var byID: [String: GroupMember] = [:]
        byID.reserveCapacity(group.members.count)
        for member in group.members {
            if member.id == boundAccount { hasSelf = true }
            if byID[member.id] == nil { byID[member.id] = member }
        }
        rosterMemberIndex[message.threadID] = (hasSelf, byID)
        return hasSelf ? byID[id] : nil
    }

    func displayBody(_ message: ChatMessage) -> String {
        Self.baseDisplayBody(message, verifiedSenderID: verifiedSender(message)?.id)
    }

    func resolvedPatText(_ notice: PatNotice, in threadID: String) -> String {
        func displayName(for userID: String) -> String {
            if userID == boundAccount { return "我" }
            if let group = roster(for: threadID),
               let member = group.members.first(where: { $0.id == userID }),
               !member.displayName.isEmpty {
                return member.displayName
            }
            if let chat = chats.first(where: { $0.id == userID }), !chat.title.isEmpty {
                return chat.title
            }
            return userID
        }
        var rendered = notice.template
        if rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let suffix = (notice.patSuffix ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if notice.fromUser == boundAccount && notice.pattedUser == boundAccount {
                rendered = "我拍了拍自己" + suffix
            } else if notice.fromUser == boundAccount {
                rendered = "我拍了拍 \"\(displayName(for: notice.pattedUser))\"" + suffix
            } else if notice.pattedUser == boundAccount {
                rendered = "\"\(displayName(for: notice.fromUser))\" 拍了拍我" + suffix
            } else {
                rendered = "\"\(displayName(for: notice.fromUser))\" 拍了拍 \"\(displayName(for: notice.pattedUser))\"" + suffix
            }
            return rendered
        }
        for userID in [notice.fromUser, notice.pattedUser] {
            rendered = rendered.replacingOccurrences(of: "${\(userID)}", with: displayName(for: userID))
        }
        while let start = rendered.range(of: "${"),
              let end = rendered.range(of: "}", range: start.upperBound..<rendered.endIndex) {
            let tokenID = String(rendered[start.upperBound..<end.lowerBound])
            rendered.replaceSubrange(start.lowerBound..<end.upperBound, with: displayName(for: tokenID))
        }
        return rendered
    }

    func appendLocalPatNotice(
        chatID: String,
        targetUserID: String,
        patSuffix: String?,
        serverMessageID: String?,
        clientMessageID: String? = nil,
        localID: UInt32? = nil,
        createdAt: UInt32? = nil
    ) {
        guard isOpen else { return }
        let notice = PatNotice(
            fromUser: boundAccount,
            pattedUser: targetUserID,
            template: "",
            patSuffix: patSuffix,
            clientMessageId: clientMessageID,
            localId: localID
        )
        let body = resolvedPatText(notice, in: chatID)
        let messageID = serverMessageID.flatMap { $0.isEmpty ? nil : $0 } ?? "local-pat-\(UUID().uuidString.lowercased())"
        let stamp = createdAt.map(TimeInterval.init) ?? Date().timeIntervalSince1970
        _ = edit { state in
            if state.messages.contains(where: { $0.threadID == chatID && $0.id == messageID }) {
                return
            }
            state.messages.append(
                ChatMessage(
                    id: messageID,
                    threadID: chatID,
                    body: body,
                    outgoing: true,
                    timestamp: stamp,
                    systemNoticeType: 10_002,
                    patNotice: notice,
                    countsAsUnread: false,
                    recallWindowSeconds: 120
                )
            )
        }
    }

    func removeRecalledPat(_ key: MessageKey) {
        guard isOpen else { return }
        _ = edit { state in
            Self.markRecalled([key], in: &state)
        }
    }

    func appendLocalGroupNote(
        chatID: String,
        noteID: String,
        title: String,
        format: String?,
        extra: String?,
        renderedBody: String,
        entries: [GroupNoteEntry],
        serverMessageID: String?,
        createdAt: TimeInterval
    ) {
        guard isOpen else { return }
        let messageID = serverMessageID.flatMap { $0.isEmpty ? nil : $0 } ?? "local-note-\(UUID().uuidString.lowercased())"
        let payload = GroupNotePayload(
            noteId: noteID,
            title: title,
            format: format,
            extra: extra,
            authorId: boundAccount,
            entries: entries,
            complete: true
        )
        _ = edit { state in
            if state.messages.contains(where: { $0.threadID == chatID && $0.id == messageID }) {
                return
            }
            state.messages.append(
                ChatMessage(
                    id: messageID,
                    threadID: chatID,
                    body: renderedBody,
                    outgoing: true,
                    timestamp: createdAt,
                    attachedGroupNote: payload
                )
            )
        }
    }

    func canRecallPat(_ key: MessageKey, now: Date = .now) -> Bool {
        guard isOpen,
              let row = storedRow(key),
              row.patNotice != nil,
              row.outgoing,
              row.patNotice?.fromUser == boundAccount,
              !isRecalled(row.serviceKey),
              TextDelivery.validServerID(key.serverOrLocalID) else {
            return false
        }
        let window = TimeInterval(row.recallWindowSeconds ?? 120)
        return now.timeIntervalSince1970 - row.timestamp <= window
    }

    static func baseDisplayBody(_ message: ChatMessage, verifiedSenderID: String? = nil) -> String {
        if let record = message.callHistory { return record.searchableText }
        if let projection = message.applicationMessage, !projection.placeholder {
            if let payment = projection.paymentState, let label = payment.label(outgoing: message.outgoing) {
                return (payment.kind == .transfer ? "转账消息" : "红包消息") + "\n同步状态：" + label
            }
            switch projection.paymentRole {
            case "creator": return "群收款消息\n本账号发起"
            case "payer": return "群收款消息\n原消息列为付款人"
            case "notInvolved": return "群收款消息\n原消息未列本账号为付款人"
            default: break
            }
        }
        if message.localMentionEveryone == true, message.body.hasPrefix(MentionScope.everyonePrefix) {
            return "@所有人\u{2005}" + String(message.body.dropFirst(MentionScope.everyonePrefix.count))
        }
        if let file = message.attachedFile { return "文件 · " + file.name }
        if let card = message.attachedLink { return card.kind.title + " · " + card.headline }
        if let record = message.attachedForward {
            return record.title.map { "合并转发 · " + $0 } ?? "合并转发"
        }
        if let card = message.attachedContact { return "联系人名片 · " + card.headline }
        if let pin = message.attachedLocation { return "位置 · " + pin.headline }
        if let verifiedSenderID {
            let envelope = verifiedSenderID + ":\n"
            if message.body.hasPrefix(envelope) { return String(message.body.dropFirst(envelope.count)) }
        }
        return message.body
    }

    func staticLocation(for key: MessageKey) -> StaticLocationCard? {
        guard isOpen, let row = storedRow(key).flatMap({ $0.isLocal ? nil : $0 }),
              !isRecalled(row.key), !isRecalled(row.serviceKey),
              let card = row.attachedLocation, card.isValid else { return nil }
        return card
    }

    func copyableChatText(_ row: ChatMessage) -> String? {
        guard isOpen, !isRecalled(row.key), !isRecalled(row.serviceKey),
              !row.isSystemNotice, row.callHistory == nil, !row.isUnsupportedApplicationMessage,
              row.localPicture != true, row.protectedAttachmentBytes == 0,
              row.attachedImage == nil, row.attachedFile == nil, row.attachedVideo == nil,
              row.attachedVoice == nil, row.attachedSticker == nil, row.attachedLink == nil,
              row.attachedForward == nil, !row.hasStaticCard,
              !row.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // A verified incoming group sender prefix is transport framing, not text.
        if let sender = verifiedSender(row) {
            let envelope = sender.id + ":\n"
            if row.body.hasPrefix(envelope) { return String(row.body.dropFirst(envelope.count)) }
        }
        return row.body
    }

    func forwardablePlainText(_ row: ChatMessage) -> String? {
        guard hasOpenLiveInbox, isLocalReadRecord(row), TextDelivery.validServerID(row.id),
              row.delivery == nil, row.quoteServerID == nil, row.embeddedQuote == nil,
              row.applicationMessage == nil, canReadLocalThread(row.threadID),
              !PrivateThread(account: boundAccount, peer: row.threadID).enabled,
              let text = copyableChatText(row), (1...MessageForwardReview.textLimit).contains(text.utf8.count),
              !text.utf8.contains(0), !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("XME1:") else { return nil }
        if ConversationCategory.peerFamily(row.threadID) == 2, !row.outgoing, verifiedSender(row) == nil { return nil }
        return text
    }

    private func forwardReply(_ row: ChatMessage) -> String? {
        guard row.forwardAppType == 57, let target = row.quoteKey, target.threadID == row.threadID,
              permitsSavedForward(row, reply: true), !row.hasStaticCard, row.attachedLink == nil, row.attachedForward == nil,
              row.attachedImage == nil, row.attachedFile == nil, row.attachedSticker == nil, row.attachedVoice == nil, row.attachedVideo == nil,
              !isRecalled(target), snapshot.quoteBlockedThreads?.contains(target.threadID) != true,
              !row.body.contains("XME1:"), !row.body.contains(".xmepriv"), ForwardedRecord.safe(row.body,max:MessageForwardReview.textLimit) else { return nil }
        return row.body
    }

    func forwardCandidateLabel(_ row: ChatMessage) -> String? {
        if let reply = forwardReply(row) { return "引用回复 · " + reply }
        if let card = reviewedCard(row) { return card.body + " · " + String(card.detail.prefix(120)) }
        if let media = reviewedMedia(row) { return media.label }
        return forwardablePlainText(row)
    }

    private func permitsSavedForward(_ row: ChatMessage, reply: Bool = false, rich:Bool = false) -> Bool {
        guard hasOpenLiveInbox, isLocalReadRecord(row), TextDelivery.validServerID(row.id),
              row.delivery == nil, (reply || (row.quoteServerID == nil && row.embeddedQuote == nil)), row.applicationMessage == nil || (rich && row.forwardRich != nil && row.validRichCard),
              !row.isSystemNotice, row.callHistory == nil, canReadLocalThread(row.threadID),
              !PrivateThread(account: boundAccount, peer: row.threadID).enabled,
              !isRecalled(row.key), !isRecalled(row.serviceKey),
              ConversationCategory.peerFamily(row.threadID) != 2 || row.outgoing || verifiedSender(row) != nil else { return false }
        return true
    }

    func reviewedMedia(_ row: ChatMessage) -> ReviewedForwardMedia? {
        guard permitsSavedForward(row), !row.hasStaticCard, row.attachedVoice == nil,
              row.attachedLink == nil, row.attachedForward == nil,
              [row.attachedImage != nil, row.attachedFile != nil, row.attachedVideo != nil, row.attachedSticker != nil].filter({ $0 }).count == 1 else { return nil }
        if let photo = row.attachedImage, photo.isValid, photo.variants.contains(where: { $0 != .thumbnail }),
           let packet = photo.protectedPacket {
            return .init(kind: .photo, packet: packet, label: "图片 · #"+row.id)
        }
        if let video = row.attachedVideo, video.isValid, !video.copies.isEmpty,
           let packet = video.protectedPacket {
            return .init(kind: .video, packet: packet, label: "视频 · #"+row.id, combineEligible: video.copies.contains { $0.kind == .standard })
        }
        if let file = row.attachedFile, file.isValid, PrivateMessageCodec.id(for: file.name) == nil, let packet = file.protectedPacket {
            return .init(kind: .file, packet: packet, label: "文件 · "+file.name, name: file.name)
        }
        if let sticker = row.attachedSticker, sticker.isValid, let packet = sticker.protectedPacket, let digest = sticker.digest {
            return .init(kind: .sticker, packet: packet, label: "表情 · #"+row.id, digest: digest)
        }
        return nil
    }

    private func reviewedCard(_ row: ChatMessage) -> ReviewedForwardCard? {
        guard permitsSavedForward(row,rich:true) else { return nil }
        if let info=row.forwardRich, row.validRichCard {return .rich(info)}
        // Older music/video rows can prove the upstream combined link fields,
        // but not the absence of extra playback data needed for a separate card.
        if let ty=row.forwardAppType, [3,4].contains(ty), let link=row.attachedLink, link.isValid,
           (ty==3 && link.kind == .music || ty==4 && link.kind == .video), let url=link.url, link.destination != nil {
            var fields=["url":url];fields["title"]=link.title;fields["des"]=link.summary;fields["sourcedisplayname"]=link.source
            let publicLink=ForwardRichInfo(kind:ty,fields:fields,identity:[:],separate:false)
            if publicLink.valid {return .rich(publicLink)}
        }
        if let saved = row.attachedForward, row.body == "合并转发", saved.isValid,
           let title = saved.title, ForwardedRecord.safe(title, max:1024), let transcript = saved.transcript, !saved.truncated {
            var content = saved.shareRecord
            var permitted = row.forwardAppType
            // Old media records sometimes still own the original scoped AddMsg.
            // Rendered text or a downloaded fragment cannot prove the parent's permission.
            if content == nil, permitted != 0, let packet = saved.protectedPacket,
               let result = try? RustSync.reproject([.init(kind:5, payload:Array(packet))], account:boundAccount),
               result.messages.count == 1, let orig = result.messages.first, orig.key == row.key,
               orig.timestamp == row.timestamp, orig.outgoing == row.outgoing, orig.groupSenderID == row.groupSenderID,
               let record = orig.attachedForward, record.title == title, record.summary == saved.summary,
               record.transcript == transcript, record.items == saved.items, !record.truncated {
                content = record.shareRecord; permitted = orig.forwardAppType
            }
            if permitted == 19 || permitted == 40, let xml = content {
                return .record(.init(title:title, summary:saved.summary, xml:xml, transcript:transcript))
            }
        }
        if let pin = row.attachedLocation, row.validStaticCard { return .location(pin) }
        if let contact = row.attachedContact, row.validStaticCard, !isContactRemoved(contact.username), contactRemovalAttempt(for: contact.username) == nil {
            var info = contact.forwardInfo
            // Older personal cards already kept their individually scoped AddMsg for Add Friend.
            if info == nil, let bytes = contact.protectedPacket, let decoded = try? RustSync.reproject([.init(kind: 5, payload: Array(bytes))], account: boundAccount),
               decoded.messages.count == 1, let original = decoded.messages.first, original.key == row.key,
               original.timestamp == row.timestamp, original.outgoing == row.outgoing, original.groupSenderID == row.groupSenderID {
                info = original.attachedContact?.forwardInfo
            }
            if let info, info.matches(contact) { return .contact(info) }
        }
        if row.forwardAppType == 5, let web = row.attachedLink, web.kind == .link, web.canSend, !row.hasStaticCard, row.body == "链接卡片" { return .web(web) }
        return nil
    }

    private func reviewedForwardItem(_ key: MessageKey) -> ReviewedForwardItem? {
        guard let row = localReadMessage(key, thread: key.threadID), let body = forwardCandidateLabel(row),
              let time = UInt32(exactly: row.timestamp), time > 0 else { return nil }
        let sender: String
        if row.outgoing { sender = boundAccount }
        else if ConversationCategory.peerFamily(key.threadID) == 2 {
            guard let verified = verifiedSender(row) else { return nil }
            sender = verified.id
        } else { sender = key.threadID }
        // Do not transmit this user's private remark or room alias.
        let nickname = isContactRemoved(sender) ? nil : snapshot.directory?.contacts[sender]?.nickname
        if let reply = forwardReply(row) {
            var reference = row.forwardQuote?.using(row.embeddedQuote)
            if reference?.id != row.quoteServerID || reference?.valid != true { reference = nil }
            if let original = quoteContext(for: row)?.original, original.body.contains("XME1:") || original.attachedFile.map({ PrivateMessageCodec.id(for:$0.name) != nil }) == true || original.forwardAppType == 0 {
                reference = nil
            }
            return .init(key:key,time:time,sender:sender,name:nickname ?? sender,text:reply,quoteID:row.quoteServerID,quote:reference)
        }
        return .init(key: key, time: time, sender: sender, name: nickname ?? sender, text: body, card: reviewedCard(row), media: reviewedMedia(row))
    }

    func reviewMessageForward(keys: [MessageKey], to recipient: String, mode: ManualForwardMode,
                              title: String, note: String) -> MessageForwardReview? {
        guard let first = keys.first, (1...100).contains(keys.count), Set(keys).count == keys.count,
              keys.allSatisfy({ $0.threadID == first.threadID }), recipient != first.threadID,
              canReadLocalThread(recipient), !PrivateThread(account: boundAccount, peer: recipient).enabled,
              note.utf8.count <= MessageForwardReview.textLimit, !note.utf8.contains(0), !note.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("XME1:"),
              note.isEmpty || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              mode != .combine || MessageForwardReview.validTitle(title)
        else { return nil }
        let items = keys.compactMap(reviewedForwardItem)
        guard items.count == keys.count, items.allSatisfy({ (mode == .combine ? $0.allowsCombine : $0.card?.rich?.separate != false) && $0.mediaAvailable(account: boundAccount, mode: mode) }) else { return nil }
        return .init(account: boundAccount, source: first.threadID, recipient: recipient,
                     recipientTitle: currentTitle(describe(recipient)), mode: mode, items: items, title: title, note: note)
    }

    private func stillMatches(_ item: ReviewedForwardItem) -> Bool {
        guard let current = reviewedForwardItem(item.key) else { return false }
        return current == item && current.text.utf8.elementsEqual(item.text.utf8) && current.name.utf8.elementsEqual(item.name.utf8)
    }

    func permitsMessageForward(_ r: MessageForwardReview, part: Int? = nil) -> Bool {
        guard r.validShape, hasOpenLiveInbox, boundAccount == r.account, ContinuousClock.now < r.deadline,
              canReadLocalThread(r.recipient), !PrivateThread(account: boundAccount, peer: r.recipient).enabled,
              currentTitle(describe(r.recipient)) == r.recipientTitle else { return false }
        if let part, r.mode == .separate, r.items.indices.contains(part) { return stillMatches(r.items[part]) }
        // At confirmation, before a combined card or its trailing note, verify
        // the entire reviewed selection. Separate steps only consume one source.
        return r.items.allSatisfy(stillMatches)
    }

    func ownsForwardAsset(_ asset: ForwardAsset, delivery: TextDelivery, review: MessageForwardReview) -> Bool {
        guard let stamp = delivery.forwardBatch, stamp.valid, stamp.mode == .separate, review.mode == .separate,
              stamp.attempt == review.id, stamp.digest == review.digest, stamp.count == review.count,
              review.items.indices.contains(stamp.part), let media = review.items[stamp.part].media,
              asset.matches(media), stamp.media == asset.kind, stamp.assetHash == asset.fingerprint, delivery.phase == .submitting,
              delivery.account == boundAccount, delivery.recipient == review.recipient,
              delivery.manualForwardFingerprint == MessageForwardReview.hash(["separate-text-v1",review.account,review.source,
                review.items[stamp.part].key.serverOrLocalID,review.recipient]),
              permitsMessageForward(review, part: stamp.part) else { return false }
        let key = MessageKey(threadID: review.recipient, serverOrLocalID: "local-" + delivery.operation)
        guard activeText.contains(key), let row = storedRow(key), row.delivery == delivery,
              delivery.validates(message: row, in: boundAccount) else { return false }
        switch asset {
        case .picture(let v): return row.originalPhotoSource == v.originalSource
        case .video(let v): return row.attachedVideo == v.summary
        case .file(let v): return row.attachedFile == v.summary
        case .sticker(let v): return row.attachedSticker?.digest == v.id
        }
    }

    func ownsForwardHandoff(_ intent: TextSubmission, review: MessageForwardReview) -> Bool {
        let d = intent.delivery
        guard let stamp = d.forwardBatch, stamp.media == nil, stamp.valid, stamp.attempt == review.id, stamp.digest == review.digest,
              stamp.mode == review.mode, stamp.count == review.count,
              stamp.card == (review.mode == .separate && review.items.indices.contains(stamp.part) ? review.items[stamp.part].card?.kind : nil),
              let expectedBody = review.body(at: stamp.part),
              intent.body.utf8.elementsEqual(expectedBody.utf8),
              d.phase == .submitting, d.recipient == review.recipient, intent.confirmedRecipient == d.recipient,
              d.account == review.account, d.account == boundAccount, intent.mentions.isEmpty,
              !intent.mentionEveryone, intent.quote == nil,
              let row = storedRow(.init(threadID: d.recipient, serverOrLocalID: "local-" + d.operation))
        else { return false }
        if stamp.card != nil {
            guard let card = review.items[stamp.part].card, row.attachedLocation == card.location, row.attachedLink == card.web, row.attachedContact == card.contactSummary, row.attachedForward == card.record?.receipt, row.forwardRich == card.rich else { return false }
        }
        return row.body.utf8.elementsEqual(intent.body.utf8) && row.delivery == d &&
            (!stamp.combinedCard || row.attachedForward?.title == review.title) && permitsMessageForward(review, part: stamp.part)
    }

    /// Every transport handoff has its own durable row. On any ambiguous or partial
    /// outcome stop, including after restarting the app; never enqueue the rest.
    @MainActor
    func submitMessageForward(_ r: MessageForwardReview, permitted: () -> Bool,
                              prepareAsset: ((ReviewedForwardItem) async -> ForwardAsset?)? = nil,
                              submitAsset: ((ForwardAsset, TextDelivery) async -> TextSubmissionOutcome)? = nil,
                              submit: (TextSubmission, Bool) async -> TextSubmissionOutcome) async -> ForwardProgress {
        var result = ForwardProgress()
        guard !forwardingBatch, permitted(), permitsMessageForward(r), canReserveSendSlots(r.count) else { return result }
        forwardingBatch = true
        defer { forwardingBatch = false }
        let digest = r.digest
        let prior = snapshot.messages.compactMap(\.delivery).filter { $0.forwardBatch?.digest == digest }
        let groups = Dictionary(grouping: prior) { $0.forwardBatch!.attempt }
        guard groups[r.id] == nil, !groups.values.contains(where: { deliveries in
            let accepted = deliveries.filter { $0.phase == .accepted }.count
            return deliveries.contains { [.submitting, .needsReview].contains($0.phase) } ||
                (accepted > 0 && accepted != deliveries.first?.forwardBatch?.count)
        }) else { result.outcome = .needsReview; return result }
        let fingerprints = r.items.map { item in
            MessageForwardReview.hash(["separate-text-v1", r.account, r.source, item.key.serverOrLocalID, r.recipient])
        }
        let unresolved = Set(snapshot.messages.compactMap { row -> String? in
            guard let delivery = row.delivery, [.submitting, .needsReview].contains(delivery.phase) else { return nil }
            return delivery.manualForwardFingerprint
        })
        guard r.mode == .combine || unresolved.isDisjoint(with: fingerprints) else { result.outcome = .needsReview; return result }
        for index in 0..<r.count {
            guard !Task.isCancelled, permitted(), permitsMessageForward(r, part: index), canReserveSendSlots() else { return result }
            let combined = r.mode == .combine && index == 0
            let isNote = !r.note.isEmpty && index == r.count - 1
            guard let body = r.body(at: index) else { return result }
            if !combined, !isNote, let media = r.items[index].media {
                guard let prepareAsset, let submitAsset, let asset = await prepareAsset(r.items[index]), asset.matches(media),
                      permitted(), !Task.isCancelled, permitsMessageForward(r, part: index) else { result.outcome = .notSubmitted; return result }
                let stamp = ForwardBatchStamp(digest: digest, attempt: r.id, part: index, count: r.count, mode: .separate, media: media.kind, assetHash: asset.fingerprint)
                let local: LocalMedia
                switch asset {
                case .picture(let v): local = .picture(v.originalSource)
                case .video(let v): local = .video(v.summary)
                case .file(let v): local = .file(v.summary)
                case .sticker(let v): local = .sticker(v.id)
                }
                let outcome = await performMediaSend(to: r.recipient, confirmed: r.recipient, account: r.account,
                    media: local, now: .now, preview: asset.preview, forward: (stamp,fingerprints[index])) { delivery in
                    guard permitted(), !Task.isCancelled, self.permitsMessageForward(r, part: index) else { return .notSubmitted }
                    return await submitAsset(asset, delivery)
                }
                switch outcome {
                case .notStarted: result.outcome = .notSubmitted
                case .receiptNotSaved: result.outcome = .needsReview
                case .recorded(let phase): result.outcome = phase
                }
                guard result.outcome == .accepted else { return result }
                result.accepted += 1
                continue
            }
            let operation = UUID().uuidString.lowercased(), time = Date.now.timeIntervalSince1970.rounded(.down)
            let client = TextDelivery.protocolID(for: operation)
            guard let stamp = UInt32(exactly: time), client != 0,
                  !snapshot.messages.contains(where: { $0.delivery?.clientID == client }) else { return result }
            let card = combined || isNote ? nil : r.items[index].card
            let marker = ForwardBatchStamp(digest: digest, attempt: r.id, part: index, count: r.count, mode: r.mode, card: card?.kind)
            let fingerprint = combined || isNote ? MessageForwardReview.hash([digest, String(index)]) : fingerprints[index]
            guard !snapshot.messages.contains(where: { row in
                guard let d = row.delivery else { return false }
                return d.manualForwardFingerprint == fingerprint && [.submitting, .needsReview].contains(d.phase)
            }) else { result.outcome = .needsReview; return result }
            let delivery = TextDelivery(operation: operation, clientID: client, createdAt: stamp, account: boundAccount,
                                        recipient: r.recipient, phase: .submitting, forwardBatch: marker, manualForwardFingerprint: fingerprint)
            let record: ForwardedRecord? = combined ? .init(title: r.title, summary: nil, truncated: false, locatorHash: nil) : card?.record?.receipt
            let row = ChatMessage(id: "local-" + operation, threadID: r.recipient, body: body, outgoing: true,
                                  timestamp: time, delivery: delivery, attachedLink: card?.web, attachedForward: record, attachedContact: card?.contactSummary, attachedLocation: card?.location, forwardRich:card?.rich)
            guard delivery.validates(message: row, in: boundAccount), edit({ state in
                state.messages.append(row); state.deletedConversations?.remove(r.recipient)
            }) else { return result }
            let response = await submit(.init(delivery: delivery, body: body, confirmedRecipient: r.recipient), combined)
            guard let i = snapshot.messages.firstIndex(where: { $0.key == row.key && $0.delivery == delivery }) else {
                result.outcome = .needsReview; return result
            }
            var settled = delivery
            switch response {
            case .simulated, .completedFileUpload:
                // Neither result acknowledges a live text or card handoff.
                settled.finish(.needsReview)
            case .accepted(let id) where snapshot.messages.contains(where: {
                $0.key != row.key && $0.threadID == r.recipient && $0.delivery?.serverID == id
            }):
                settled.finish(.needsReview)
            default: settled.finish(response)
            }
            guard edit({ $0.messages[i].delivery = settled }) else { result.outcome = .needsReview; return result }
            let phase = settled.phase
            result.outcome = phase
            guard phase == .accepted else { return result }
            result.accepted += 1
        }
        return result
    }

    func currentCopyableChatText(for key: MessageKey) -> String? {
        guard let row = storedRow(key) else { return nil }
        return copyableChatText(row)
    }

    func mentionsThisAccount(_ message: ChatMessage) -> Bool {
        guard !message.outgoing, let ids = message.mentionIDs,
              message.threadID.hasSuffix("@chatroom") || message.threadID.hasSuffix("@im.chatroom") else { return false }
        return ids.contains(boundAccount) || ids.contains("notify@all")
    }

    func mentionChoices(_ room: String) -> [GroupMember] {
        guard room.hasSuffix("@chatroom"), let roster = roster(for: room), roster.complete,
              roster.members.contains(where: { $0.id == boundAccount }) else { return [] }
        return roster.members.filter { $0.id != boundAccount && MentionScope.validID($0.id) }
            .sortedByDirectoryKey { memberSortKey($0) }
    }

    /// Search labels are presentation only: never substitute them for the
    /// display name in MentionScope or any on-wire recipient/roster check.
    func memberSearchDetails(_ member: GroupMember, includePrivate: Bool = true) -> [String] {
        var seen: Set<String> = [member.id, member.displayName]
        var candidates = member.nickname.map { [$0] } ?? []
        if includePrivate && !isContactRemoved(member.id) && contactRemovalAttempt(for: member.id) == nil {
            candidates += snapshot.directory?.contacts[member.id]?.names ?? []
        }
        return candidates.filter { seen.insert($0).inserted }
    }

    func memberMatches(_ member: GroupMember, query: PeerSearchQuery, includePrivate: Bool = true) -> Bool {
        query.isEmpty || query.matches([member.displayName, member.id] + memberSearchDetails(member, includePrivate: includePrivate))
    }

    func matchingGroupMembers(_ members: [GroupMember], query: String) -> [GroupMember] {
        let search = PeerSearchQuery(query)
        return members.filter { search.isEmpty || memberMatches($0, query: search) }.sortedByDirectoryKey { memberSortKey($0) }
    }

    /// A complete roster with a privileged role is a UI hint. The Rust
    /// session still needs fresh contact/roster evidence for every handoff.
    func canOfferMentionEveryone(in room: String) -> Bool {
        guard source == nil, GroupCreationDraft.validRoom(room), canMessageIdentity(room),
              let roster = roster(for: room), roster.room == room, roster.complete,
              let own = roster.members.first(where: { $0.id == boundAccount }) else { return false }
        return own.role == .owner || own.role == .admin
    }

    func permitsMentions(_ ids: [String], in room: String, everyone: Bool = false) -> Bool {
        if everyone { return ids.isEmpty && canOfferMentionEveryone(in: room) }
        if ids.isEmpty { return true }
        guard ids.count <= 128, Set(ids).count == ids.count else { return false }
        let members = Set(mentionChoices(room).map(\.id))
        return ids.allSatisfy { members.contains($0) }
    }

    /// Only cached, authenticated text originals may be sent as quotes. An
    /// incoming group sender must be verified in this room's membership.
    func quoteOriginal(_ key: MessageKey, cachedOnly: Bool = false) -> QuoteOriginal? {
        guard snapshot.recalled?.contains(key) != true,
              snapshot.quoteBlockedThreads?.contains(key.threadID) != true,
              TextDelivery.validServerID(key.serverOrLocalID),
              let message = storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 }),
              !message.isSystemNotice, message.callHistory == nil, message.applicationMessage == nil,
              message.quoteServerID == nil, message.attachedImage == nil, message.attachedFile == nil, message.attachedVideo == nil, message.attachedVoice == nil,
              message.attachedSticker == nil, message.attachedLink == nil, message.attachedForward == nil,
              !message.hasStaticCard, let time = UInt32(exactly: message.timestamp), time > 0 && time <= UInt32(Int32.max) else {
            return nil
        }
        let group = key.threadID.hasSuffix("@chatroom") || key.threadID.hasSuffix("@im.chatroom")
        let sender = verifiedSender(message)
        if group && !message.outgoing && (sender == nil || !key.threadID.hasSuffix("@chatroom")) { return nil }
        let body = displayBody(message)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !body.utf8.contains(0), body.utf8.count <= 16 * 1024 else { return nil }
        return .init(key: key, body: body, sentAt: time, outgoing: message.outgoing, groupSenderID: sender?.id)
    }

    /// The selected image must still exist in this account snapshot and
    /// must not be recalled. Never accept arbitrary URLs or a pasted packet.
    func picture(for key: MessageKey, cachedOnly: Bool = false) -> AttachedPicture? {
        guard snapshot.recalled?.contains(key) != true else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 })?.attachedImage
    }

    func file(for key: MessageKey, cachedOnly: Bool = false) -> AttachedFile? {
        guard snapshot.recalled?.contains(key) != true else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 })?.attachedFile
    }

    func forwarded(for key: MessageKey) -> ForwardedRecord? {
        guard let row = storedRow(key).flatMap({ $0.isLocal ? nil : $0 }),
              !isRecalled(row.serviceKey) else { return nil }
        return row.attachedForward
    }

    @discardableResult
    func retainForwarded(_ text: ForwardedText, for key: MessageKey, expected stub: ForwardedRecord) -> Bool {
        guard forwarded(for: key) == stub,
              var verified = stub.replacingStub(with: text) else { return false }
        if ![19, 40].contains(storedRow(key)?.forwardAppType ?? 0) { verified.shareRecord = nil }
        if sqliteInbox == nil, let xml = verified.shareRecord, snapshot.messages.reduce(0, { $0 + $1.protectedAttachmentBytes }) + xml.utf8.count > InboxSnapshot.maxAttachmentEvidenceBytes {
            verified.shareRecord = nil
        }
        return edit { state in
            guard let index = state.messages.firstIndex(where: { !$0.isLocal && $0.key == key }),
                  state.messages[index].attachedForward != verified else { return }
            state.messages[index].attachedForward = verified
            if source == nil { state.recordSyncActivity([.init(kind: .messageUpdated, message: key)]) }
        }
    }

    @discardableResult
    func retainExpandedCard(_ card: ChatMessage, replacing original: ChatMessage) -> Bool {
        guard hasOpenLiveInbox, original.pendingCardPacket != nil, card.pendingCardPacket == nil,
              card.key == original.key, !card.isLocal, !isRecalled(card.serviceKey),
              original.timestamp == card.timestamp, original.outgoing == card.outgoing,
              original.groupSenderID == card.groupSenderID, original.mentionIDs == card.mentionIDs,
              !card.isUnsupportedApplicationMessage, card.expandedFromBigXML == nil, card.delivery == nil,
              !card.isSystemNotice, card.callHistory == nil,
              let index = snapshot.messages.firstIndex(of: original)
        else { return false }
        return edit { state in
            var verified = card
            verified.expandedFromBigXML = true
            if verified.quoteKey.map({ state.recalled?.contains($0) == true }) == true {
                verified.embeddedQuote = nil; verified.forwardQuote = nil
            }
            state.messages[index] = verified
            state.recordSyncActivity([.init(kind: .messageUpdated, message: card.key)])
        }
    }

    func link(for key: MessageKey, cachedOnly: Bool = false) -> LinkCard? {
        guard let row = storedRow(key, cachedOnly: cachedOnly),
              !isRecalled(row.serviceKey) else { return nil }
        return row.attachedLink
    }

    func webLink(in row: ChatMessage) -> ChatWebLink? {
        guard isOpen, !isRecalled(row.key), !isRecalled(row.serviceKey) else { return nil }
        if let card = row.attachedLink, let address = card.destination {
            return .init(id: row.key, source: .card(card), address: address)
        }
        guard row.quoteServerID == nil, let source = copyableChatText(row),
              let address = ChatWebLink.plainAddress(source) else { return nil }
        return .init(id: row.key, source: .plain(source), address: address)
    }

    func webLink(for key: MessageKey) -> ChatWebLink? {
        storedRow(key).flatMap(webLink(in:))
    }

    func quotedWebLink(for key: MessageKey, cachedOnly: Bool = false) -> ChatWebLink? {
        guard let row = localReadMessage(key, thread: key.threadID, cachedOnly: cachedOnly), let target = row.quoteKey,
              let context = quoteContext(for: row, cachedOnly: cachedOnly), context.state == .embedded,
              let card = context.excerpt?.link, let address = card.destination else { return nil }
        return .init(id: key, source: .quotedCard(card, target: target), address: address)
    }

    func isCurrentWebLink(_ link: ChatWebLink) -> Bool {
        let current = link.isQuoted ? quotedWebLink(for: link.id) : webLink(for: link.id)
        return current == link
    }

    func channelsCard(for key: MessageKey, cachedOnly: Bool = false) -> LinkCard? {
        guard !key.serverOrLocalID.hasPrefix("local-"), let card = link(for: key, cachedOnly: cachedOnly),
              card.kind == .channels, card.channelsPacket != nil, card.isValid else { return nil }
        return card
    }

    func channelsCoverEvidence(for key: MessageKey, cachedOnly: Bool = false) -> Data? {
        guard TextDelivery.validServerID(key.serverOrLocalID), canReadLocalThread(key.threadID),
              let card = link(for: key, cachedOnly: cachedOnly), card.isValid else { return nil }
        return card.coverEvidence
    }

    func sticker(for key: MessageKey, cachedOnly: Bool = false) -> AttachedSticker? {
        guard snapshot.recalled?.contains(key) != true else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 })?.attachedSticker
    }

    func demoSticker(for key: MessageKey) throws -> Data {
        guard source != nil, boundAccount == "demo_self", key.threadID == "demo_notes",
              key.serverOrLocalID == "1016", let item = sticker(for: key), item.protectedPacket != nil else {
            throw InboxError.invalidPayload
        }
        let builtIn = try OutgoingSticker.builtin(0)
        guard builtIn.id == item.digest else { throw InboxError.invalidPayload }
        return builtIn.original
    }

    func voice(for key: MessageKey, cachedOnly: Bool = false) -> AttachedVoice? {
        guard snapshot.recalled?.contains(key) != true else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 })?.attachedVoice
    }

    func demoVoice(for key: MessageKey) throws -> Data {
        guard source != nil, boundAccount == "demo_self", key.threadID == "demo_notes",
              key.serverOrLocalID == "1015", voice(for: key)?.protectedPacket != nil else {
            throw InboxError.invalidPayload
        }
        let wav = try RustSync.result(maximum: VoiceWave.maxBytes, copy: xm_demo_voice)
        guard VoiceWave.accepts(wav) else { throw InboxError.invalidPayload }
        return wav
    }

    func video(for key: MessageKey, cachedOnly: Bool = false) -> AttachedVideo? {
        guard snapshot.recalled?.contains(key) != true else { return nil }
        return storedRow(key, cachedOnly: cachedOnly).flatMap({ $0.isLocal ? nil : $0 })?.attachedVideo
    }

    func demoVideo(for key: MessageKey, copy: VideoKind) throws -> Data {
        guard source != nil, boundAccount == "demo_self", key.threadID == "demo_notes", key.serverOrLocalID == "1014",
              copy == .standard, let video = video(for: key), video.protectedPacket != nil,
              let offered = video.copies.first else { throw InboxError.invalidPayload }
        let bytes = try RustSync.result(maximum: OutgoingVideo.maxBytes, copy: xm_demo_video)
        guard UInt64(bytes.count) == offered.byteCount else { throw InboxError.invalidPayload }
        return bytes
    }

    /// Older versions could retain the packet for the standard copy while
    /// hiding a larger original. Re-read one selected card from its own bytes.
    func enrichVideo(for key: MessageKey) {
        guard let old = video(for: key), old.copies.count < 2, let packet = old.protectedPacket,
              let page = try? RustSync.reproject([.init(kind: 5, payload: Array(packet))],
                                                 account: boundAccount),
              page.messages.count == 1, let row = page.messages.first,
              row.key == key, let enriched = row.attachedVideo, enriched.enriches(old),
              let prior = storedRow(key) else { return }
        var expected = prior
        expected.attachedVideo = enriched
        guard expected == row else { return }
        edit { state in
            if let i = state.messages.firstIndex(where: { $0.key == key }) {
                state.messages[i].attachedVideo = enriched
            }
        }
    }

    @MainActor
    func applyMediaGroupBackfill(_ updates: [MessageKey: (id: String, count: Int?)], in threadID: String) {
        guard isOpen, !updates.isEmpty, !receiveCommitInProgress else { return }
        if let sqliteInbox, let inboxGeneration {
            do {
                let rows = try sqliteInbox.syncSelection(keys: Set(updates.keys), recalls: [], threads: [],
                                                         account: boundAccount, generation: inboxGeneration).rows
                var changedRows: [ChatMessage] = []
                for var row in rows {
                    guard let info = updates[row.key], !info.id.isEmpty else { continue }
                    var modified = false
                    if row.imageGroupID == nil {
                        row.imageGroupID = info.id
                        modified = true
                    }
                    if row.imageGroupCount == nil, let c = info.count {
                        row.imageGroupCount = c
                        modified = true
                    }
                    if modified { changedRows.append(row) }
                }
                guard !changedRows.isEmpty else { return }
                let next = snapshot.metadata()
                let written = try sqliteInbox.saveChanges(next, rows: changedRows, generation: inboxGeneration)
                let affected: Set<String> = [threadID]
                let delta = try? sqliteInbox.changedSummaries(threads: affected, account: boundAccount, generation: written)
                publishSQLiteCommit(next, database: sqliteInbox, generation: written, affected: affected, summaries: delta)
            } catch {
                // Non-fatal local enrichment; keep existing cached state intact.
            }
        } else {
            _ = edit { state in
                for index in state.messages.indices {
                    let key = state.messages[index].key
                    guard let info = updates[key], !info.id.isEmpty else { continue }
                    if state.messages[index].imageGroupID == nil {
                        state.messages[index].imageGroupID = info.id
                    }
                    if state.messages[index].imageGroupCount == nil, let c = info.count {
                        state.messages[index].imageGroupCount = c
                    }
                }
            }
        }
    }

    func demoFile(for key: MessageKey) throws -> Data {
        guard source != nil, boundAccount == "demo_self", key.threadID == "demo_notes",
              key.serverOrLocalID == "1013", let file = file(for: key), file.protectedPacket != nil
        else { throw InboxError.invalidPayload }
        let bytes = try RustSync.result(maximum: 1024, copy: xm_demo_file)
        guard UInt64(bytes.count) == file.byteCount else { throw InboxError.invalidPayload }
        return bytes
    }

    func demoPicture(for key: MessageKey, variant: PictureVariant) throws -> Data {
        guard source != nil, boundAccount == "demo_self",
              key.threadID == "demo_notes", key.serverOrLocalID == "1012",
              picture(for: key)?.variants.contains(variant) == true else { throw InboxError.invalidPayload }
        return try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
    }

    func unread(in id: String) -> Int { snapshot.unread[id, default: 0] }
    func isPinned(_ id: String) -> Bool {
        threadPreferences(for: id)?.pinned ?? snapshot.directory?.contacts[id]?.pinned ?? snapshot.pinned.contains(id)
    }

    func isMuted(_ id: String) -> Bool {
        threadPreferences(for: id)?.muted ?? (snapshot.directory?.contacts[id]?.muted == true)
    }

    func pendingConversationMetadata(excluding: Set<String> = []) -> [String] {
        chats.lazy.map(\.id).filter {
            !excluding.contains($0) && self.needsConversationMetadata($0)
        }.prefix(ConversationMetadataPass.maximumPeers).map { $0 }
    }

    func needsConversationMetadata(_ peer: String) -> Bool {
        snapshot.directory?.contacts[peer]?.businessKind == nil &&
            peer.caseInsensitiveCompare(boundAccount) != .orderedSame &&
            !isContactRemoved(peer) && contactRemovalAttempt(for: peer) == nil &&
            ConversationCategory.peerFamily(peer) == 3
    }

    func matchingChats(_ query: String) -> [Chat] {
        conversationListing(query, categories: []).chats
    }

    /// Only value-backed data crosses to the worker. The isolated search
    /// evaluator has no persistence or live packet source and never escapes.
    private struct InboxSearchCapture: @unchecked Sendable {
        let committed: InboxSnapshot
        let demo: Bool
        let open: Bool
    }

    private init(searchCapture: InboxSearchCapture, database: SQLiteInbox? = nil, generation: Int64? = nil) {
        source = searchCapture.demo ? FixturePacketSource() : nil
        boundAccount = searchCapture.committed.account
        disk = nil
        sqliteInbox = database
        inboxGeneration = generation
        oldPreferences = nil
        snapshot = searchCapture.committed
        isOpen = searchCapture.open
    }

    @MainActor
    func searchInboxInBackground(_ request: InboxSearchRequest, revision: UUID,
                                 permitted: () -> Bool) async -> InboxSearchResults? {
        guard !Task.isCancelled, permitted(), inboxSearchRevision == revision else { return nil }
        guard let sqliteInbox, inboxGeneration != nil else {
            return await readInboxInBackground(revision: revision, permitted: permitted) { reader in
                reader.inboxSearch(request.term, scope: request.scope, messageCategories: request.categories,
                                   messageLimit: request.messageLimit)
            }
        }
        var useFTS = false
        if request.scope.includes(.messages) {
            let account = boundAccount
            do {
                while !useFTS {
                    try Task.checkCancellation()
                    guard permitted(), inboxSearchRevision == revision else { return nil }
                    // This is a derived index, not a new inbox generation.
                    // Let the account's receive writer run between batches.
                    useFTS = try await receiveStorageWorker.run {
                        try sqliteInbox.buildSearchBatch(account: account)
                    }
                    if !useFTS { await Task.yield() }
                }
            } catch is CancellationError { return nil }
              catch {
                // A missing runtime module or no space for the derived
                // index must not hide existing messages or require reload.
                useFTS = false
            }
        }
        guard !Task.isCancelled, permitted(), inboxSearchRevision == revision, let generation = inboxGeneration else {
            return nil
        }
        let capture = InboxSearchCapture(committed: snapshot.metadata(), demo: false, open: isOpen)
        let hitsUseFTS = useFTS
        let worker = Task.detached(priority: .userInitiated) {
            try DemoStore(searchCapture: capture, database: sqliteInbox, generation: generation)
                .indexedSearch(request, database: sqliteInbox, generation: generation, useFTS: hitsUseFTS)
        }
        let result = try? await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, permitted(), inboxSearchRevision == revision else { return nil }
        return result
    }

    private struct SearchRank: Comparable {
        let stamp: Double
        let tie: String
        let part: Int
        let key: MessageKey
        init(_ row: ChatMessage) {
            let voice = row.attachedVoice?.localPart
            self.stamp = row.timestamp
            self.tie = voice?.sequence.uuidString ?? row.id
            self.part = Int(voice?.index ?? 0)
            self.key = row.key
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            let a = (lhs.stamp, lhs.tie, lhs.part, lhs.key.serverOrLocalID)
            let b = (rhs.stamp, rhs.tie, rhs.part, rhs.key.serverOrLocalID)
            if a != b { return a > b }
            return lhs.key.threadID < rhs.key.threadID
        }
    }

    private func indexedSearch(_ request: InboxSearchRequest, database: SQLiteInbox,
                               generation: Int64, useFTS: Bool) throws -> InboxSearchResults {
        var result = inboxSearch(request.term, scope: request.scope, messageCategories: request.categories,
                                 messageLimit: request.messageLimit, includeMessages: false)
        guard request.scope.includes(.messages) else { return result }
        let includes: (String) -> Bool = { thread in
            let business = self.snapshot.directory?.contacts[thread]?.businessKind
            return request.categories.isEmpty ||
                ConversationCategory.classify(thread, business: business).map(request.categories.contains) == true
        }
        var ranked: [(rank: SearchRank, hit: ConversationSearchHit)] = []
        let visit: (ChatMessage) -> Void = { row in
            guard let (text, range) = self.messageSearchMatch(row, term: request.term) else { return }
            result.messageCount += 1
            let rank = SearchRank(row)
            if ranked.count == request.messageLimit, let last = ranked.last, !(rank < last.rank) { return }
            let chat = self.describe(row.threadID)
            let hit = ConversationSearchHit(id: row.key, chat: chat, title: self.currentTitle(chat),
                                            timestamp: row.date, snippet: .init(text, range: range))
            // FTS postings are not in timeline order. Keep only a bounded
            // newest-first window and never hold full candidate messages.
            var low = 0, high = ranked.count
            while low < high {
                let mid = (low + high) / 2
                if ranked[mid].rank < rank { low = mid + 1 } else { high = mid }
            }
            ranked.insert((rank, hit), at: low)
            if ranked.count > request.messageLimit { ranked.removeLast() }
        }
        if useFTS {
            try database.scanSearchMatches(request.term, account: boundAccount, generation: generation,
                                           includes: includes, visit: visit)
        } else {
            try database.scanVisible(account: boundAccount, generation: generation, includes: includes, visit: visit)
        }
        result.messages = ranked.map(\.hit)
        return result
    }

    @MainActor
    func readInboxInBackground<T: Sendable>(revision: UUID, permitted: () -> Bool,
                                           read: @escaping @Sendable (DemoStore) -> T) async -> T? {
        guard !Task.isCancelled, permitted(), inboxSearchRevision == revision else { return nil }
        let capture = InboxSearchCapture(committed: snapshot, demo: source != nil, open: isOpen)
        let worker = Task.detached(priority: .userInitiated) {
            read(DemoStore(searchCapture: capture))
        }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, permitted(), inboxSearchRevision == revision else { return nil }
        return result
    }

    /// Search only this inbox. A directory hit is not proof of a sendable
    /// identity; opening a result goes through the ordinary write guards.
    func inboxSearch(_ input: String, scope: InboxSearchScope, messageCategories: Set<ConversationCategory>,
                     messageLimit: Int, includeMessages: Bool = true) -> InboxSearchResults {
        guard !Task.isCancelled, let term = InboxSearchScope.term(input) else { return .init() }
        var results = InboxSearchResults()
        if includeMessages, scope.includes(.messages) {
            let listing = conversationListing(term, categories: messageCategories, messageLimit: max(1, messageLimit))
            results.messages = listing.messageHits
            results.messageCount = listing.messageMatchCount
        }
        guard scope != .messages, !Task.isCancelled else { return results }
        let directory = snapshot.directory?.identities ?? []
        let rows = directoryRows(adding: chats, includeFileTransfer: scope.includes(.others))
        let pendingContactRemoval = Set((snapshot.contactRemovalAttempts ?? []).map(\.peer))
        let leaving = Set((snapshot.groupEditAttempts ?? []).filter { $0.change.kind == .leave }.map { $0.change.room })
        let peerQuery = PeerSearchQuery(term)
        let matching = rows.filter {
            !Task.isCancelled && $0.id.caseInsensitiveCompare(boundAccount) != .orderedSame &&
                !isGroupDeparted($0.id) && !isContactRemoved($0.id) &&
                !leaving.contains($0.id) && !pendingContactRemoval.contains($0.id) &&
                self.matchesIdentity($0, query: peerQuery)
        }.sortedByDirectoryKey(directorySortKey)
        for row in matching {
            let family = ConversationCategory.peerFamily(row.id)
            if row.group || family == 2 {
                if scope.includes(.groups) {
                    results.groups.append(row.group ? row : .init(id: row.id, title: row.title,
                                                                   symbol: "person.2.fill", tint: row.tint, group: true))
                }
            } else if (family == 3 || family == 4) &&
                        (directory.contains(row.id) || source != nil && knownChats.contains(row)) {
                if scope.includes(.contacts) { results.contacts.append(row) }
            } else if scope.includes(.others) {
                results.others.append(row)
            }
        }
        if scope.includes(.others) {
            var matched: [String: String] = [:]
            for event in snapshot.friendRequests ?? [] {
                if event.incoming, let key = event.peerKey, matched[key] == nil,
                   key != boundAccount.lowercased(),
                   event.peer.localizedStandardContains(term) || event.greeting.localizedStandardContains(term) {
                    matched[key] = event.greeting
                }
            }
            results.requests = incomingFriends.compactMap {
                guard let key = $0.peerKey, let greeting = matched[key] else { return nil }
                return .init(id: key, peer: $0.peer, greeting: greeting)
            }
        }
        return results
    }

    func conversationListing(_ query: String, categories: Set<ConversationCategory>,
                             messageLimit: Int = 0) -> ConversationListing {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerQuery = PeerSearchQuery(term)
        if !usesIndexedHistory || !term.isEmpty { prepareConversationIndex() }
        let latest = usesIndexedHistory ? (overview()?.latest ?? [:]) : (conversationIndex?.latest ?? [:])
        var counts: [ConversationCategory: Int] = [:]
        var totalUnread = 0
        var unclassified = 0
        typealias Candidate = (row: ChatMessage, chat: Chat, title: String, text: String, range: Range<String.Index>)
        var candidates: [Candidate] = []
        let limit = max(0, min(messageLimit, InboxSnapshot.maxMessages))
        let matches = chats.filter { chat in
            let business = snapshot.directory?.contacts[chat.id]?.businessKind
            let category = ConversationCategory.classify(chat.id, business: business)
            let unread = unread(in: chat.id)
            totalUnread += unread
            if let category {
                counts[category, default: 0] += unread
            } else if needsConversationMetadata(chat.id) {
                unclassified += 1
            }
            guard categories.isEmpty || category.map({ categories.contains($0) }) == true else { return false }
            if term.isEmpty { return true }
            guard term.utf8.count <= 512 else { return false }
            let title = currentTitle(chat)
            var found = matchesIdentity(chat, query: peerQuery)
            if limit == 0 && found { return true }
            let rows = conversationIndex?.rows[chat.id] ?? []
            for row in Self.projectVisible(rows, recalled: snapshot.recalled ?? []) {
                if Task.isCancelled { break }
                guard let result = messageSearchMatch(row, term: term) else { continue }
                found = true
                if limit == 0 { break }
                candidates.append((row, chat, title, result.0, result.1))
                }
            return found
        }.sorted { first, second in
            let pinA = isPinned(first.id)
            let pinB = isPinned(second.id)
            if pinA != pinB { return pinA }
            let a = latest[first.id]?.timestamp ?? 0
            let b = latest[second.id]?.timestamp ?? 0
            return a == b ? first.id < second.id : a > b
        }
        let hits = candidates.sorted {
            if Self.messageBefore($1.row, $0.row) { return true }
            if Self.messageBefore($0.row, $1.row) { return false }
            return $0.chat.id < $1.chat.id
        }.prefix(limit).map {
            ConversationSearchHit(id: $0.row.key, chat: $0.chat, title: $0.title, timestamp: $0.row.date,
                                  snippet: .init($0.text, range: $0.range))
        }
        return .init(chats: matches, latest: latest, unread: counts, totalUnread: totalUnread,
                     unclassifiedCount: unclassified, messageHits: hits, messageMatchCount: candidates.count)
    }

    private func messageSearchMatch(_ row: ChatMessage, term: String) -> (String, Range<String.Index>)? {
        guard !isRecalled(row.serviceKey) else { return nil }
        let fields = Self.messageSearchFields(row, display: displayBody(row))
        for case let text? in fields {
            if let range = text.localizedStandardRange(of: term), !range.isEmpty { return (text, range) }
        }
        return nil
    }

    static func messageSearchFields(_ row: ChatMessage, display: String) -> [String?] {
        let card = row.attachedLink
        let bundle = row.attachedForward
        let contact = row.attachedContact
        let place = row.attachedLocation
        return [
            display, card?.title, card?.summary, card?.url, card?.source,
            bundle?.title, bundle?.summary, bundle?.transcript, contact?.nickname,
            contact?.username, place?.name, place?.address, row.attachedFile?.name,
        ]
    }

    func refresh() {
        guard let source else { return }
        guard isOpen else { open(); return }
        do {
            let next = try collect(since: snapshot, source: source, countUnread: true)
            let added = next.messages.count - snapshot.messages.count
            if next != snapshot { try commit(next) }
            status = added > 0 ? .updated(added) : .caughtUp
        } catch {
            // In particular, a disk failure never publishes a new cursor or rows.
            status = .failed
        }
    }

    var moreMessagesPending: Bool { snapshot.syncContinuation != nil }

    @MainActor
    func refreshLive(authorized: () -> Bool, queueReceivedMedia: Bool = false,
                     mediaArrivalWindow: ClosedRange<TimeInterval>? = nil, didCommit: () -> Void = {}, fetch: ([UInt8]) async throws -> SyncPage) async {
        guard source == nil, !receiveCommitInProgress, !Task.isCancelled, authorized() else { return }
        lastReceiveCode = nil
        if !isOpen {
            if let disk = disk as? DiskInbox {
                let prepared = await Self.prepareLiveInbox(account: boundAccount, disk: disk, sqlite: sqliteInbox)
                guard !Task.isCancelled, authorized() else { return }
                if !isOpen { open { try prepared.loaded.get() } }
            } else { open() }
        }
        guard isOpen else { lastReceiveCode = storageSpaceShortage ? .storage : .localData; return }
        lastReceivedRows = []
        let baseline = snapshot
        let baselineGeneration = inboxGeneration
        var continuation = baseline.syncContinuation ?? .init()
        var cursor = baseline.cursor
        if baseline.syncContinuation == nil, !cursor.isEmpty { _ = continuation.advance(to: cursor) }
        do {
            var pages: [SyncPage] = []
            for _ in 1...InboxSyncContinuation.pagesPerBurst {
                let page = try await fetch(cursor)
                try Task.checkCancellation()
                guard authorized() else { return }
                if page.hasMore || page.cursor != cursor {
                    guard continuation.advance(to: page.cursor) else { throw InboxError.noCursorProgress }
                }
                pages.append(page)
                cursor = page.cursor
                if !page.hasMore { break }
            }
            guard snapshot.sharesMessages(with: baseline), snapshot == baseline,
                  inboxGeneration == baselineGeneration, let last = pages.last else { throw InboxError.conflictingReplay }
            let input = ReceiveBatch(baseline: baseline, pages: pages, continuation: last.hasMore ? continuation : nil)
            if let sqliteInbox, let baselineGeneration {
                let prepared = try await receiveStorageWorker.run {
                    try Self.prepareReceive(input, database: sqliteInbox, generation: baselineGeneration)
                }
                try Task.checkCancellation()
                guard authorized() else { return }
                guard !receiveCommitInProgress, inboxGeneration == baselineGeneration,
                      snapshot.sharesMessages(with: baseline), snapshot == baseline else { throw InboxError.conflictingReplay }
                if prepared.hasWrite {
                    receiveCommitInProgress = true
                    do {
                        let commitResult = try await receiveStorageWorker.run {
                            try Task.checkCancellation()
                            let mediaArrivals = queueReceivedMedia
                                ? prepared.received.filter {
                                    AutomaticMediaItem.supportsDurableArrival($0)
                                        && (mediaArrivalWindow?.contains($0.timestamp) ?? true)
                                }.map(\.key) : []
                            let generation: Int64
                            if let rows = prepared.changed {
                                generation = try sqliteInbox.saveChanges(prepared.staged, rows: rows, generation: baselineGeneration,
                                    newlyRecalled: (prepared.staged.recalled ?? []).subtracting(prepared.working.recalled ?? []),
                                    mediaArrivals: mediaArrivals, cancellable: true)
                            } else {
                                generation = try sqliteInbox.save(prepared.staged, replacing: prepared.working,
                                                                  generation: baselineGeneration,
                                                                  mediaArrivals: mediaArrivals, cancellable: true)
                            }
                            // Once the file commits, publish the same generation
                            // even if the view or connection was cancelled.
                            let summaries = prepared.affected.flatMap { scope in
                                scope.isEmpty ? nil : try? sqliteInbox.changedSummaries(threads: scope,
                                    account: prepared.staged.account, generation: generation)
                            }
                            return ReceiveCommit(generation: generation, summaries: summaries)
                        }
                        publishSQLiteCommit(prepared.staged, database: sqliteInbox,
                                            generation: commitResult.generation, affected: prepared.affected,
                                            summaries: commitResult.summaries)
                        finishReceiveCommit(permitLocalEdits: !Task.isCancelled && authorized())
                    } catch {
                        finishReceiveCommit(permitLocalEdits: !Task.isCancelled && authorized())
                        switch error {
                        case InboxError.noSpace, InboxError.overLimit, InboxError.conflictingReplay, is CancellationError:
                            throw error
                        default: throw InboxReceiveCode.storage
                        }
                    }
                }
                guard !Task.isCancelled, authorized() else { return }
                lastReceivedRows = prepared.received
                lastReceiveCode = last.hasMore ? .more : prepared.newIncoming ? .saved : prepared.incoming ? .replay : .empty
                status = last.hasMore ? .continuing(prepared.added) : (prepared.added > 0 ? .updated(prepared.added) : .caughtUp)
            } else {
                let prepared = try Self.prepareReceive(input, database: nil, generation: nil)
                if prepared.hasWrite {
                    do { try commitRecallProjection(prepared.staged) }
                    catch InboxError.overLimit { throw InboxError.overLimit }
                    catch { throw InboxReceiveCode.storage }
                }
                lastReceivedRows = prepared.received
                lastReceiveCode = last.hasMore ? .more : prepared.newIncoming ? .saved : prepared.incoming ? .replay : .empty
                status = last.hasMore ? .continuing(prepared.added) : (prepared.added > 0 ? .updated(prepared.added) : .caughtUp)
            }
            didCommit()
        } catch is CancellationError {
            return
        } catch InboxError.noSpace {
            if authorized() { storageSpaceShortage = true; lastReceiveCode = .storage; status = .storageLimit }
        } catch InboxError.overLimit {
            if authorized() { lastReceiveCode = .storage; status = .storageLimit }
        } catch {
            if authorized() {
                switch error {
                case let code as InboxReceiveCode: lastReceiveCode = code
                case InboxError.noCursorProgress: lastReceiveCode = .cursor
                case InboxError.conflictingReplay: lastReceiveCode = .concurrent
                default: lastReceiveCode = .localData
                }
                status = .failed
            }
        }
    }

    struct PrivateDestructionSelection {
        let generation: Int64
        let keys: Set<MessageKey>
        let serviceKeys: Set<MessageKey>
        let ids: Set<UUID>
    }

    func selectPrivateDestruction(thread: String) throws -> PrivateDestructionSelection {
        guard isCachedOrdinaryContact(thread), !receiveCommitInProgress,
              let database = sqliteInbox, let generation = inboxGeneration else { throw InboxError.conflictingReplay }
        let rows = try database.privateFilesForDestruction(thread: thread, account: boundAccount, generation: generation)
        guard !rows.contains(where: { activeText.contains($0.key) }) else { throw InboxError.conflictingReplay }
        let serviceKeys = Set(rows.map(\.serviceKey))
        return .init(generation: generation, keys: Set(rows.map(\.key)).union(serviceKeys), serviceKeys: serviceKeys,
                     ids: Set(rows.compactMap { $0.attachedFile.flatMap { PrivateMessageCodec.id(for: $0.name) } }))
    }

    func commitPrivateDestruction(_ selection: PrivateDestructionSelection, thread: String,
                                  through: TimeInterval, archivedIDs: Set<UUID>) throws {
        guard !receiveCommitInProgress, isCachedOrdinaryContact(thread),
              let database = sqliteInbox, let generation = inboxGeneration, selection.generation == generation
        else { throw InboxError.conflictingReplay }
        var next = snapshot.metadata()
        var fences = next.privateEraseFences ?? [:]
        var fence = fences[thread] ?? .init(through: through, ids: [])
        fence.through = max(fence.through, through)
        fence.ids.formUnion(selection.ids)
        fence.ids.formUnion(archivedIDs)
        fences[thread] = fence
        next.privateEraseFences = fences
        let affected = selection.keys.union(selection.serviceKeys)
        next.localRecallHistory?.remove(affected)
        next.recalled?.subtract(affected)
        next.recallAttempts?.removeAll { affected.contains($0.key) }
        Self.storeUnread(Self.exactUnread(in: snapshot).subtracting(affected), in: &next)
        try next.validate(for: boundAccount, sqlite: true, partialRows: true)
        let committed = try database.destroyPrivateFiles(next, thread: thread, keys: selection.keys, generation: generation)
        inboxGeneration = committed
        scopedChangedThreads = [thread]
        scopedSummaryChanges = nil
        snapshot = database.deferHistory(next, generation: committed)
        scopedChangedThreads = nil
        invalidateSentMediaPreviews()
    }

    func allConversationKeys(in thread: String) throws -> Set<MessageKey> {
        if usesIndexedHistory {
            guard let database = sqliteInbox, let generation = inboxGeneration else {
                throw InboxError.conflictingReplay
            }
            return try database.allMessageKeys(in: thread, account: boundAccount, generation: generation)
        }
        var keys: Set<MessageKey> = []
        for row in snapshot.messages where row.threadID == thread {
            keys.insert(row.key)
            keys.insert(row.serviceKey)
        }
        return keys
    }

    func commitConversationDeletion(thread: String, removedKeys: Set<MessageKey>) throws {
        guard !receiveCommitInProgress, !thread.isEmpty,
              !activeText.contains(where: { $0.threadID == thread })
        else { throw InboxError.conflictingReplay }
        attachmentDrafts.removeValue(forKey: thread)
        var next = usesIndexedHistory ? snapshot.metadata() : snapshot
        next.unread.removeValue(forKey: thread)
        next.readCutoffs?.removeValue(forKey: thread)
        next.readAttempts?.removeValue(forKey: thread)
        next.paymentObservations = next.paymentObservations?.filter { $0.value.thread != thread }
        next.pinned.remove(thread)
        next.composerDrafts?.removeValue(forKey: thread)
        next.directory?.createdRooms?.remove(thread)
        next.unmutedObservedAt?.removeValue(forKey: thread)
        var deleted = next.deletedConversations ?? []
        deleted.insert(thread)
        next.deletedConversations = deleted
        next.unreadMessageKeys = next.unreadMessageKeys.map { $0.filter { $0.threadID != thread } }
        next.recalled = next.recalled.map { $0.filter { $0.threadID != thread } }
        next.localRecallHistory?.remove(removedKeys)
        next.recallAttempts?.removeAll { $0.key.threadID == thread }
        Self.storeUnread(Self.exactUnread(in: snapshot).filter { $0.threadID != thread }, in: &next)

        if usesIndexedHistory {
            guard let database = sqliteInbox, let generation = inboxGeneration else {
                throw InboxError.conflictingReplay
            }
            try next.validate(for: boundAccount, sqlite: true, partialRows: true)
            let committed = try database.deleteConversation(next, thread: thread, generation: generation)
            inboxGeneration = committed
            conversationIndex = nil
            databaseSummary = nil
            scopedChangedThreads = [thread]
            scopedSummaryChanges = nil
            snapshot = database.deferHistory(next, generation: committed)
            scopedChangedThreads = nil
            invalidateSentMediaPreviews()
        } else {
            next.messages.removeAll { $0.threadID == thread }
            try next.validate(for: boundAccount)
            conversationIndex = nil
            snapshot = next
            invalidateSentMediaPreviews()
        }
    }

    func deleteLocalConversation(_ thread: String) {
        guard source != nil, !thread.isEmpty else { return }
        let keys = (try? allConversationKeys(in: thread)) ?? []
        try? commitConversationDeletion(thread: thread, removedKeys: keys)
    }

    func privateRecallIDs(in thread: String) -> Set<String> {
        Set((snapshot.recalled ?? []).lazy.filter { $0.threadID == thread }.map(\.serverOrLocalID))
    }

    func privateFileRecalls(thread: String) async throws -> [PrivateMessageCodec.AttachmentIdentity: Date] {
        guard isCachedOrdinaryContact(thread), canReadLocalThread(thread),
              let database = sqliteInbox, let generation = inboxGeneration else { throw InboxError.missingDatabase }
        let account = boundAccount
        let recalled = privateRecallIDs(in: thread)
        let files = try await receiveStorageWorker.run {
            try database.privateFileRecalls(thread: thread, account: account, generation: generation, recalled: recalled)
        }
        guard boundAccount == account, inboxGeneration == generation, canReadLocalThread(thread)
        else { throw InboxError.conflictingReplay }
        return files
    }

    func privateFileRows(thread: String, offset: Int) async throws -> [ChatMessage] {
        guard isCachedOrdinaryContact(thread), canReadLocalThread(thread),
              let database = sqliteInbox, let generation = inboxGeneration else { throw InboxError.missingDatabase }
        let account = boundAccount
        let recalled = privateRecallIDs(in: thread)
        let rows = try await receiveStorageWorker.run {
            try database.privateFileRows(thread: thread, account: account, generation: generation, offset: offset, recalled: recalled)
        }
        guard inboxGeneration == generation, canReadLocalThread(thread) else { throw InboxError.conflictingReplay }
        return rows.filter(isLocalReadRecord)
    }

    func privateFileRetry(thread: String, filename: String) -> FailedFileRetry? {
        guard isCachedOrdinaryContact(thread),
              let row = snapshot.messages.first(where: {
                  $0.threadID == thread && $0.isLocal && $0.attachedFile?.name == filename && !isRecalled($0.serviceKey)
              }) else { return nil }
        return failedFileRetry(row.key)
    }

    /// A successful empty read is distinct from an unavailable database.
    /// The downloader must not acknowledge jobs against an unread inbox.
    func mediaArrivalRows(_ keys: Set<MessageKey>) async throws -> [MessageKey: ChatMessage] {
        guard let database = sqliteInbox, let generation = inboxGeneration else { throw InboxError.missingDatabase }
        let account = boundAccount
        let rows = try await receiveStorageWorker.run {
            try database.selectedRows(keys, account: account, generation: generation)
        }
        guard boundAccount == account, inboxGeneration == generation else { throw InboxError.conflictingReplay }
        return Dictionary(rows.lazy.filter(isLocalReadRecord).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func mediaArrivals(after: SQLiteInbox.MediaArrival?, limit: Int = 16) async throws -> [SQLiteInbox.MediaArrival] {
        guard let database = sqliteInbox else { return [] }
        let account = boundAccount
        return try await receiveStorageWorker.run { try database.mediaArrivals(account: account, after: after, limit: limit) }
    }

    func updateMediaArrival(_ arrival: SQLiteInbox.MediaArrival, bit: Int64?, retry: Bool = false) async throws {
        guard let database = sqliteInbox else { return }
        let account = boundAccount
        try await receiveStorageWorker.run { try database.updateMediaArrival(arrival, account: account, bit: bit, retry: retry) }
    }

    func clearMediaArrivals(mask: Int64? = nil) async throws {
        guard let database = sqliteInbox else { return }
        let account = boundAccount
        try await receiveStorageWorker.run { try database.clearMediaArrivals(account: account, mask: mask) }
    }

    private struct ReceiveBatch: @unchecked Sendable {
        let baseline: InboxSnapshot
        let pages: [SyncPage]
        let continuation: InboxSyncContinuation?
    }

    private struct PreparedReceive: @unchecked Sendable {
        let working: InboxSnapshot
        let staged: InboxSnapshot
        let changed: [ChatMessage]?
        let affected: Set<String>?
        let added: Int
        let incoming: Bool
        let newIncoming: Bool
        let received: [ChatMessage]
        let hasWrite: Bool
    }

    private struct ReceiveCommit: @unchecked Sendable {
        let generation: Int64
        let summaries: SQLiteInbox.Summary?
    }

    private static func prepareReceive(_ batch: ReceiveBatch, database: SQLiteInbox?, generation: Int64?) throws -> PreparedReceive {
        let baseline = batch.baseline
        let narrow = database != nil && generation != nil && (baseline.unreadMessageKeys != nil || baseline.unread.isEmpty)
        var working = baseline
        var knownThreads = Set<String>()
        if narrow, let database, let generation {
            var keys = Set(batch.pages.flatMap { $0.messages.map(\.key) })
            let recalls = Set(batch.pages.flatMap { $0.recalls ?? [] })
            let readThreads = Set(batch.pages.flatMap { ($0.readCutoffs ?? [:]).keys })
            var threads = readThreads
            for page in batch.pages {
                threads.formUnion((page.rosterVersions ?? [:]).keys)
                threads.formUnion((page.announcementVersions ?? [:]).keys)
            }
            keys.formUnion((baseline.unreadMessageKeys ?? []).lazy.filter { readThreads.contains($0.threadID) })
            var payments: [PaymentUpdate] = []
            for page in batch.pages {
                let pending = page.paymentUpdates ?? []
                guard pending.count <= 256, pending.allSatisfy({ $0.isValid(for: baseline.account) })
                else { throw InboxError.invalidPayload }
                payments.append(contentsOf: pending)
            }
            let selection = try database.syncSelection(keys: keys, recalls: recalls, threads: threads,
                                                       account: baseline.account, generation: generation, payments: payments)
            working.messages = selection.rows
            knownThreads = selection.knownThreads
        } else {
            working.messages = try baseline.checkedMessages()
        }
        var staged = working
        staged.syncContinuation = nil
        var known = index(working)
        var incoming = false, newIncoming = false
        for page in batch.pages {
            try Task.checkCancellation()
            for row in page.messages where !row.outgoing && !row.isSystemNotice {
                incoming = true
                if known[row.key] == nil { newIncoming = true }
            }
            try apply(page, to: &staged, known: &known, countUnread: true, sqlite: database != nil,
                      partialRows: narrow, knownThreads: knownThreads)
            for row in page.messages {
                staged.deletedConversations?.remove(row.threadID)
            }
        }
        staged.syncContinuation = batch.continuation
        let hasWrite = staged != working
        if hasWrite { recordMessageSync(from: working, in: &staged) }
        let prior = index(working)
        let received = staged.messages.filter { row in
            prior[row.key] == nil || (prior[row.key]?.attachedVoice?.streamState == .pending &&
                                     row.attachedVoice?.streamState != .pending)
        }
        let changed = narrow ? staged.messages.filter { $0 != prior[$0.key] } : nil
        let affected = changed.map {
            Set($0.map(\.threadID)).union((staged.recalled ?? []).subtracting(working.recalled ?? []).map(\.threadID))
        }
        return .init(working: working, staged: staged, changed: changed, affected: affected,
                     added: staged.messages.count - working.messages.count, incoming: incoming,
                     newIncoming: newIncoming, received: received, hasWrite: hasWrite)
    }

    private func publishSQLiteCommit(_ state: InboxSnapshot, database: SQLiteInbox, generation: Int64,
                                     affected: Set<String>?, summaries: SQLiteInbox.Summary?) {
        inboxGeneration = generation
        storageSpaceShortage = false
        metadataOnlyChange = affected?.isEmpty == true
        scopedChangedThreads = affected
        scopedSummaryChanges = summaries
        snapshot = database.deferHistory(state, generation: generation)
        scopedChangedThreads = nil
        scopedSummaryChanges = nil
        metadataOnlyChange = false
    }

    private func finishReceiveCommit(permitLocalEdits: Bool) {
        receiveCommitInProgress = false
        let reads = deferredLocalRead
        deferredLocalRead.removeAll()
        let visibleReads = deferredVisibleReads
        deferredVisibleReads.removeAll()
        let drafts = deferredDraftWrites
        deferredDraftWrites.removeAll()
        guard permitLocalEdits else { return }
        for thread in reads { markRead(thread) }
        for key in visibleReads { _ = markVisibleMessageRead(key) }
        for action in drafts.values { action() }
    }

    private static func index(_ snapshot: InboxSnapshot) -> [MessageKey: ChatMessage] {
        Dictionary(uniqueKeysWithValues: snapshot.messages.map { ($0.key, $0) })
    }

    private static func recordMessageSync(from baseline: InboxSnapshot, in staged: inout InboxSnapshot) {
        let before = Self.index(baseline)
        let recalled = staged.recalled ?? []
        var changes: [LocalSyncEvent.Change] = []
        for row in staged.messages where !row.isLocal && !recalled.contains(row.serviceKey) &&
            row.attachedVoice?.isHiddenStream != true {
            guard var old = before[row.key], old.attachedVoice?.isHiddenStream != true else {
                changes.append(.init(kind: .messageCommitted, message: row.key))
                continue
            }
            // Evicting a preview packet to stay within the inbox storage
            // budget is not a remote message update.
            if row.attachedLink?.channelsCoverPacket == nil { old.attachedLink?.channelsCoverPacket = nil }
            if row.attachedForward?.shareRecord == nil { old.attachedForward?.shareRecord = nil }
            if !row.isLocal && row.forwardRich == nil {old.forwardRich=nil}
            if old != row { changes.append(.init(kind: .messageUpdated, message: row.key)) }
        }
        let newlyRecalled = recalled.subtracting(baseline.recalled ?? [])
        for key in newlyRecalled.sorted(by: { ($0.threadID, $0.serverOrLocalID) < ($1.threadID, $1.serverOrLocalID) }) {
            changes.append(.init(kind: .messageRecalled, thread: key.threadID))
        }
        staged.recordSyncActivity(changes)
    }

    func acknowledgeSyncEvents(from cursor: LocalSyncJournal.Cursor, through id: UInt64) -> Bool {
        guard source == nil, isOpen, var journal = snapshot.syncJournal,
              journal.acknowledge(from: cursor, through: id) else { return false }
        return edit { $0.syncJournal = journal }
    }

    private func collect(
        since initial: InboxSnapshot, source: any SyncPacketSource, countUnread: Bool
    ) throws -> InboxSnapshot {
        var staged = initial
        var known = Self.index(initial)
        for _ in 0..<8 {
            let packet = try source.packet(since: staged.cursor)
            let page = try RustSync.decode(packet, cursor: staged.cursor, account: staged.account)
            try Self.apply(page, to: &staged, known: &known, countUnread: countUnread, sqlite: sqliteInbox != nil)
            if !page.hasMore { return staged }
        }
        throw InboxError.overLimit
    }

    private func replayDeferred(in original: InboxSnapshot) -> InboxSnapshot {
        let commands = original.deferredMessageCommands(includeArchive: false)
        guard !commands.isEmpty, let page = try? RustSync.reproject(commands, account: boundAccount)
        else { return original }
        return (try? reprojectedSnapshot(original, from: commands, page: page)) ?? original
    }

    private func reprojectedSnapshot(_ original: InboxSnapshot, from commands: [DeferredCommand],
                                     page: SyncPage) throws -> InboxSnapshot {
        let retained = Set(page.deferred)
        guard page.cursor.isEmpty, !page.hasMore, retained.isSubset(of: Set(commands)),
              page.contactRemovals?.isEmpty ?? true, page.callEvents?.isEmpty ?? true
        else { throw InboxError.invalidPayload }
        var staged = original
        var known = Self.index(staged)
        // Preserve the exact order and contents of untouched records.
        // Old contact controls never supersede the live relationship.
        staged.removeProjectedDeferred(Set(commands).subtracting(retained))
        try Self.apply(.init(cursor: original.cursor, hasMore: false, messages: page.messages,
                        deferred: [], recalls: page.recalls, quoteBlockedThreads: page.quoteBlockedThreads,
                        friendRequests: page.friendRequests, readCutoffs: page.readCutoffs,
                        paymentUpdates: page.paymentUpdates),
                  to: &staged, known: &known, countUnread: false, sqlite: sqliteInbox != nil)
        return staged
    }

    var pendingProjectionCount: Int { hasOpenLiveInbox ? snapshot.deferredCount : 0 }

    func reviewLocalProjection() -> LocalProjectionReview? {
        guard hasOpenLiveInbox else { return nil }
        let commands = snapshot.deferredMessageCommands(includeArchive: true)
        guard !commands.isEmpty else { return nil }
        return .init(account: boundAccount, cursor: snapshot.cursor, commands: commands)
    }

    @MainActor
    func repairLocalProjection(_ review: LocalProjectionReview, permitted: () -> Bool) async -> LocalProjectionRepairResult {
        guard permitted(), !Task.isCancelled, reviewLocalProjection() == review else { return .changed }
        let batches = DeferredProjectionBudget.batches(review.commands)
        let worker = Task.detached(priority: .utility) {
            try batches.map { commands in
                try Task.checkCancellation()
                return try RustSync.reprojectData(commands, account: review.account)
            }
        }
        let pages: [Data]
        do {
            pages = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } catch {
            return !permitted() || Task.isCancelled ? .changed : .invalidProjection
        }
        guard permitted(), !Task.isCancelled, reviewLocalProjection() == review else { return .changed }
        let before = snapshot
        var after = before
        do {
            for (commands, data) in zip(batches, pages) {
                let page = try JSONDecoder().decode(SyncPage.self, from: data)
                after = try reprojectedSnapshot(after, from: commands, page: page)
            }
        } catch { return .invalidProjection }
        guard after != before else { return .unchanged(remaining: before.deferredCount) }
        Self.recordMessageSync(from: before, in: &after)
        do { try commitRecallProjection(after) }
        catch {
            // Keep newly recognized recall markers visible if
            // the disk rejects the repaired projection. Retain the original
            // commands so the account can try to save the repair later.
            let newlyRecalled = (after.recalled ?? []).subtracting(before.recalled ?? [])
            if !newlyRecalled.isEmpty {
                var safe = before
                var known = Self.index(before)
                let redactions = SyncPage(cursor: before.cursor, hasMore: false, messages: [],
                                          deferred: [], recalls: Array(newlyRecalled))
                if (try? Self.apply(redactions, to: &safe, known: &known, countUnread: false, sqlite: sqliteInbox != nil)) != nil {
                    snapshot = safe
                }
            }
            return .storageUnavailable
        }
        return .applied(processed: before.deferredCount - after.deferredCount,
                        addedMessages: after.messages.count - before.messages.count, remaining: after.deferredCount)
    }

    @discardableResult
    func settlePendingVoices(at now: TimeInterval = Date.now.timeIntervalSince1970) -> Int {
        guard source == nil, isOpen else { return 0 }
        if let sqliteInbox, let inboxGeneration {
            guard let pending = try? sqliteInbox.pending(1, account: boundAccount, generation: inboxGeneration),
                  pending.contains(where: { ($0.attachedVoice?.settleAt ?? 0) <= now }) else { return 0 }
        }
        let due = snapshot.messages.indices.filter {
            let row = snapshot.messages[$0]
            guard !isRecalled(row.serviceKey) else { return false }
            let voice = row.attachedVoice
            return voice?.streamState == .pending && (voice?.settleAt ?? 0) <= now
        }
        guard !due.isEmpty else { return 0 }
        let saved = edit { state in
            var unread = Self.exactUnread(in: state)
            var changes: [LocalSyncEvent.Change] = []
            for index in due {
                let row = state.messages[index]
                if row.attachedVoice?.unreadOnSettlement == true,
                   state.readCutoffs?[row.threadID].map({ row.timestamp > TimeInterval($0) }) ?? true {
                    unread.insert(row.key)
                }
                state.messages[index].attachedVoice?.streamState = .incomplete
                state.messages[index].attachedVoice?.settleAt = nil
                state.messages[index].attachedVoice?.unreadOnSettlement = nil
                changes.append(.init(kind: .messageCommitted, message: row.key))
            }
            state.recordSyncActivity(changes)
            Self.storeUnread(unread, in: &state)
        }
        return saved ? due.count : 0
    }

    private static func applyGroupHints(_ roster: [String: UInt32]?, _ detail: [String: UInt32]?,
                                        to staged: inout InboxSnapshot, threads: [String]) throws {
        let rosters = roster ?? [:], details = detail ?? [:]
        let rooms = Set(rosters.keys).union(details.keys)
        guard !rooms.isEmpty else { return }
        guard rooms.count <= 256, rooms.allSatisfy(GroupCreationDraft.validRoom),
              rosters.values.allSatisfy({ $0 > 0 }), details.values.allSatisfy({ $0 > 0 })
        else { throw InboxError.invalidPayload }
        var directory = staged.directory ?? .init()
        var rosterRequirements = directory.rosterRefreshVersions ?? [:]
        var detailRequirements = directory.announcementRefreshVersions ?? [:]
        let knownRooms = Set(threads).union(directory.identities).union(directory.createdRooms ?? [])
        var changes: [LocalSyncEvent.Change] = []
        for room in rooms.sorted() where knownRooms.contains(room) && directory.departedRooms?.contains(room) != true {
            var changed = false
            if let version = rosters[room], version > (directory.rosters[room]?.version ?? 0),
               version > (rosterRequirements[room] ?? 0),
               rosterRequirements[room] != nil || rosterRequirements.count < 256 {
                rosterRequirements[room] = version
                changed = true
            }
            if let version = details[room], version > (directory.groupAnnouncements?[room]?.version ?? 0),
               version > (detailRequirements[room] ?? 0),
               detailRequirements[room] != nil || detailRequirements.count < 256 {
                detailRequirements[room] = version
                changed = true
                // Announcement custody requires a roster. A detail-only
                // notification may be the first evidence on this device.
                if directory.rosters[room] == nil, rosterRequirements[room] == nil,
                   rosterRequirements.count < 256 {
                    rosterRequirements[room] = 1
                }
            }
            if changed { changes.append(.init(kind: .groupUpdated, thread: room)) }
        }
        if !changes.isEmpty {
            directory.rosterRefreshVersions = rosterRequirements.isEmpty ? nil : rosterRequirements
            directory.announcementRefreshVersions = detailRequirements.isEmpty ? nil : detailRequirements
            staged.directory = directory
            staged.recordSyncActivity(changes)
        }
    }

    private static func apply(
        _ page: SyncPage, to staged: inout InboxSnapshot,
        known: inout [MessageKey: ChatMessage], countUnread: Bool,
        sqlite: Bool, partialRows: Bool = false, knownThreads: Set<String> = []
    ) throws {
        let boundAccount = staged.account
        var unreadKeys = Self.exactUnread(in: staged)
        if let removed = page.contactRemovals, !removed.isEmpty {
            guard removed.count <= 256, removed.allSatisfy({
                ContactRemarkSnapshot.validPeer($0) && $0 != boundAccount
            }) else { throw InboxError.invalidPayload }
            for peer in removed { Self.confirmContactRemoval(peer, in: &staged) }
        }
        if page.stickerLibraryChanged == true { staged.stickerRefreshRevision = UUID() }
        try Self.applyGroupHints(page.rosterVersions, page.announcementVersions, to: &staged,
                                 threads: Array(knownThreads) + known.keys.map(\.threadID) + page.messages.map(\.threadID))
        if let events = page.friendRequests, !events.isEmpty {
            try Self.mergeFriendRequests(events, into: &staged)
        }
        if let blocked = page.quoteBlockedThreads, !blocked.isEmpty {
            var markers = staged.quoteBlockedThreads ?? []
            markers.formUnion(blocked)
            staged.quoteBlockedThreads = markers
        }
        if let recalls = page.recalls, !recalls.isEmpty {
            var expandedRecalls: [MessageKey] = []
            expandedRecalls.reserveCapacity(recalls.count)
            let latestBatchTime = page.messages.map(\.timestamp).max()
            for key in recalls {
                expandedRecalls.append(key)
                let mapKey = "\(key.threadID)\0\(key.serverOrLocalID)"
                if let replaced = staged.replacedUploadNotices?[mapKey] {
                    let refTime = latestBatchTime ?? replaced.replacedAt
                    if abs(refTime - replaced.replacedAt) <= 300 {
                        expandedRecalls.append(MessageKey(threadID: key.threadID, serverOrLocalID: replaced.fileMessageID))
                    }
                }
            }
            let keys = Set(expandedRecalls)
            Self.markRecalled(keys, in: &staged)
            unreadKeys.subtract(keys)
            for row in staged.messages where row.quoteKey.map(keys.contains) == true {
                known[row.key] = row
            }
        }
        let batchOverwrites = Set(page.messages.compactMap { msg -> MessageKey? in
            guard let oid = msg.overwriteNewMsgId else { return nil }
            return MessageKey(threadID: msg.threadID, serverOrLocalID: oid)
        })
        for raw in page.messages {
            guard !raw.isLocal, raw.delivery == nil, raw.localPicture == nil, raw.originalPhotoSource == nil,
                  raw.localMentionEveryone == nil,
                  raw.attachedFile?.sourceSHA256 == nil, raw.attachedVoice?.settleAt == nil,
                  raw.attachedVoice?.unreadOnSettlement == nil, raw.attachedVoice?.streamState != .incomplete,
                  raw.expandedFromBigXML == nil, raw.applicationMessage?.paymentState == nil
            else { throw InboxError.invalidPayload }
            if staged.erasedPrivateFile(raw) { continue }
            if raw.attachedFile?.uploading == true {
                let noticeMapKey = "\(raw.threadID)\0\(raw.id)"
                if batchOverwrites.contains(raw.key) ||
                    staged.replacedUploadNotices?[noticeMapKey] != nil ||
                    staged.messages.contains(where: { $0.threadID == raw.threadID && $0.overwriteNewMsgId == raw.id }) ||
                    staged.recalled?.contains(raw.serviceKey) == true {
                    continue
                }
            }
            let redacted = staged.recalled?.contains(raw.serviceKey) ?? false
            // A recall locks the already committed row. Replayed packets
            // cannot overwrite it or reconstruct a previously erased body.
            if redacted, let previous = known[raw.key] {
                guard previous.timestamp == raw.timestamp, previous.outgoing == raw.outgoing
                else { throw InboxError.conflictingReplay }
                continue
            }
            var message = redacted ? raw.redacted() : raw
            if message.quoteKey.map({ staged.recalled?.contains($0) == true }) == true {
                message.embeddedQuote = nil; message.forwardQuote = nil
            }
            let wantsUnread = countUnread && !redacted && !message.isSystemNotice && !message.outgoing &&
                message.countsAsUnread != false && message.patNotice == nil &&
                (staged.readCutoffs?[message.threadID].map { message.timestamp > TimeInterval($0) } ?? true)
            if let overwriteID = message.overwriteNewMsgId,
               let targetIndex = staged.messages.firstIndex(where: {
                   $0.threadID == message.threadID && $0.id == overwriteID && $0.attachedFile?.uploading == true
               }) {
                let priorKey = staged.messages[targetIndex].key
                staged.messages[targetIndex] = message
                known.removeValue(forKey: priorKey)
                known[message.key] = message
                unreadKeys.remove(priorKey)
                if wantsUnread { unreadKeys.insert(message.key) }
                var replacedMap = staged.replacedUploadNotices ?? [:]
                let mapKey = "\(message.threadID)\0\(overwriteID)"
                if replacedMap.count < 256 || replacedMap[mapKey] != nil {
                    replacedMap[mapKey] = ReplacedUploadNotice(fileMessageID: message.id, replacedAt: message.timestamp)
                    staged.replacedUploadNotices = replacedMap
                }
                continue
            }
            if message.attachedVoice?.streamState == .pending {
                let now = Date.now.timeIntervalSince1970
                let deadline = min(now, message.timestamp) + 90
                if deadline > now {
                    message.attachedVoice?.settleAt = deadline
                    message.attachedVoice?.unreadOnSettlement = wantsUnread
                } else {
                    message.attachedVoice?.streamState = .incomplete
                }
            }
            if let previous = known[message.key] {
                if previous.expandedFromBigXML == true, message.pendingCardPacket != nil,
                   previous.timestamp == message.timestamp, previous.outgoing == message.outgoing,
                   previous.groupSenderID == message.groupSenderID { continue }
                if let oldVoice = previous.attachedVoice, let newVoice = message.attachedVoice,
                   oldVoice.streamState != nil || newVoice.streamState != nil,
                   previous.outgoing == message.outgoing,
                   previous.groupSenderID == message.groupSenderID,
                   previous.body == "语音", message.body == previous.body,
                   !redacted, newVoice.isValid {
                    // Once completed, stale chunks and earlier cancel packets
                    // cannot overwrite valid playback. Keep the original row
                    // identity and timestamp even when the final packet differs.
                    if oldVoice.streamState == .pending || oldVoice.streamState == .incomplete {
                        let final = newVoice.streamState == nil && newVoice.protectedPacket != nil
                        if final || newVoice.streamState == .cancelled,
                           let index = staged.messages.firstIndex(where: { $0.key == previous.key }) {
                            var updated = previous
                            updated.attachedVoice = newVoice
                            staged.messages[index] = updated
                            known[updated.key] = updated
                            if !final { unreadKeys.remove(updated.key) }
                            else if (oldVoice.unreadOnSettlement == true || (oldVoice.streamState == .pending && wantsUnread)),
                               staged.readCutoffs?[updated.threadID].map({ updated.timestamp > TimeInterval($0) }) ?? true {
                                unreadKeys.insert(updated.key)
                            }
                        }
                    }
                    continue
                }
                // Earlier app builds did not project these optional fields.
                // Enrich a replay only if its already-known content agrees.
                var merged = previous
                if merged.groupSenderID == nil { merged.groupSenderID = message.groupSenderID }
                if merged.mentionIDs == nil { merged.mentionIDs = message.mentionIDs }
                if merged.embeddedQuote == nil { merged.embeddedQuote = message.embeddedQuote }
                if merged.imageGroupID == nil { merged.imageGroupID = message.imageGroupID }
                if merged.imageGroupCount == nil { merged.imageGroupCount = message.imageGroupCount }
                var confirmed = message
                if merged.forwardQuote == nil { merged.forwardQuote = confirmed.forwardQuote }
                if confirmed.forwardQuote == nil { confirmed.forwardQuote = merged.forwardQuote }
                if merged.forwardAppType == nil { merged.forwardAppType = confirmed.forwardAppType }
                if confirmed.forwardAppType == nil { confirmed.forwardAppType = merged.forwardAppType }
                if merged.forwardAppType == 0 || confirmed.forwardAppType == 0 {
                    merged.forwardAppType = 0; confirmed.forwardAppType = 0
                    merged.forwardQuote = nil; confirmed.forwardQuote = nil
                }
                if merged.forwardAppType == 0 || confirmed.forwardAppType == 0 {
                    merged.attachedForward?.shareRecord = nil; confirmed.attachedForward?.shareRecord = nil
                } else if merged.attachedForward?.shareRecord == nil {
                    merged.attachedForward?.shareRecord = confirmed.attachedForward?.shareRecord
                }
                if merged.forwardAppType == 0 || confirmed.forwardAppType == 0 { merged.forwardRich=nil; confirmed.forwardRich=nil }
                else if confirmed.forwardRich == nil && confirmed.forwardAppType != nil { merged.forwardRich = nil }
                else if merged.forwardRich == nil { merged.forwardRich = confirmed.forwardRich }
                if merged.attachedContact?.forwardInfo == nil { merged.attachedContact?.forwardInfo = confirmed.attachedContact?.forwardInfo }
                if confirmed.attachedContact?.forwardInfo == nil { confirmed.attachedContact?.forwardInfo = merged.attachedContact?.forwardInfo }
                if confirmed.groupSenderID == nil { confirmed.groupSenderID = previous.groupSenderID }
                if confirmed.mentionIDs == nil { confirmed.mentionIDs = previous.mentionIDs }
                if confirmed.embeddedQuote == nil { confirmed.embeddedQuote = previous.embeddedQuote }
                if confirmed.imageGroupID == nil { confirmed.imageGroupID = previous.imageGroupID }
                if confirmed.imageGroupCount == nil { confirmed.imageGroupCount = previous.imageGroupCount }
                if previous.applicationMessage?.subtype == 40, previous.isUnsupportedApplicationMessage,
                   previous.applicationMessage?.expansionPacket == nil, message.pendingCardPacket != nil,
                   message.applicationMessage?.subtype == 40 {
                    merged.applicationMessage = message.applicationMessage
                }
                if let older = previous.embeddedQuote, let newer = message.embeddedQuote,
                   let resolved = older.mergingEvidence(from: newer) {
                    merged.embeddedQuote = resolved
                    confirmed.embeddedQuote = resolved
                }
                if let cached = previous.attachedForward, let stub = message.attachedForward, cached.supersedes(stub) {
                    confirmed.attachedForward = cached
                }
                if let card = previous.attachedLink, let candidate = confirmed.attachedLink,
                   let combined = card.mergingChannelsEvidence(from: candidate) {
                    merged.attachedLink = combined
                    confirmed.attachedLink = combined
                }
                let sameContext = previous.timestamp == confirmed.timestamp && previous.outgoing == confirmed.outgoing &&
                    merged.groupSenderID == confirmed.groupSenderID && merged.mentionIDs == confirmed.mentionIDs
                if sameContext, previous.body == confirmed.body,
                   let old = previous.applicationMessage, let new = confirmed.applicationMessage,
                   !old.placeholder, !new.placeholder, old.subtype == new.subtype, [2000, 2001].contains(new.subtype),
                   old.paymentKey == nil || new.paymentKey == nil || old.paymentKey == new.paymentKey,
                   old.paymentRole == nil || new.paymentRole == nil || old.paymentRole == new.paymentRole {
                    var enriched = new
                    enriched.paymentKey = old.paymentKey ?? new.paymentKey
                    enriched.paymentRole = old.paymentRole ?? new.paymentRole
                    enriched.paymentState = old.paymentState
                    enriched.paymentCard = new.paymentCard ?? old.paymentCard
                    if enriched.validates(body: confirmed.body) {
                        merged.applicationMessage = enriched
                        confirmed.applicationMessage = enriched
                    }
                }
                if sameContext, let old=previous.applicationMessage, ForwardRichInfo.publicFallback(old.subtype),
                   confirmed.applicationMessage?.subtype==old.subtype, confirmed.forwardAppType==0, confirmed.isUnsupportedApplicationMessage {
                    // An authenticated replay withdrew sharing authority. Do not keep the earlier public preview.
                    merged=confirmed
                }
                if let stub = previous.applicationMessage, stub.placeholder, sameContext,
                   confirmed.validApplicationMessage, !confirmed.isUnsupportedApplicationMessage,
                   confirmed.applicationMessage?.subtype == stub.subtype ||
                       (stub.subtype == 8 && confirmed.attachedSticker != nil) ||
                       ([3, 4, 5, 51, 76].contains(stub.subtype) && confirmed.attachedLink != nil) ||
                       ([19, 40].contains(stub.subtype) && confirmed.attachedForward != nil) ||
                       (stub.subtype == 6 && confirmed.attachedFile != nil) ||
                       (stub.subtype == 57 && confirmed.quoteServerID != nil) {
                    merged = confirmed
                }
                // A still-unresolved command can never replace a recognized
                // row from the same application-message subtype.
                if let stub = confirmed.applicationMessage, stub.placeholder, sameContext,
                   previous.applicationMessage?.subtype == stub.subtype, !previous.isUnsupportedApplicationMessage,
                   !(ForwardRichInfo.publicFallback(stub.subtype) && confirmed.forwardAppType==0) {
                    continue
                }
                if let sticker = previous.attachedSticker, let enriched = confirmed.attachedSticker,
                   enriched.enriches(sticker) {
                    merged.attachedSticker = enriched
                }
                if let file = previous.attachedFile, file.protectedPacket == nil,
                   let enriched = confirmed.attachedFile, enriched.protectedPacket != nil,
                   file.name == enriched.name, file.byteCount == enriched.byteCount {
                    merged.attachedFile = enriched
                }
                if let video = previous.attachedVideo, let enriched = confirmed.attachedVideo,
                   enriched.enriches(video) {
                    merged.attachedVideo = enriched
                }
                if let picture = previous.attachedImage, let enriched = confirmed.attachedImage,
                   enriched.enriches(picture) {
                    merged.attachedImage = enriched
                }
                guard merged == confirmed else { throw InboxError.conflictingReplay }
                if merged != previous, let index = staged.messages.firstIndex(where: { $0.key == message.key }) {
                    staged.messages[index] = merged
                    known[message.key] = merged
                }
                continue
            }
            known[message.key] = message
            staged.messages.append(message)
            if wantsUnread && message.attachedVoice?.isHiddenStream != true { unreadKeys.insert(message.key) }
        }
        if let readCutoffs = page.readCutoffs, !readCutoffs.isEmpty {
            guard readCutoffs.count <= 256,
                  readCutoffs.allSatisfy({ ConversationReadBoundary.validThread($0.key) && $0.key != boundAccount && $0.value > 0 })
            else { throw InboxError.invalidPayload }
            let visibleThreads = Set(staged.messages.map(\.threadID)).union(knownThreads).union(staged.directory?.createdRooms ?? [])
            var merged = staged.readCutoffs ?? [:]
            for (thread, time) in readCutoffs where visibleThreads.contains(thread) {
                if merged[thread] != nil || merged.count < 8_000 {
                    merged[thread] = max(merged[thread] ?? 0, time)
                }
            }
            staged.readCutoffs = merged
            unreadKeys = unreadKeys.filter { key in
                guard let time = readCutoffs[key.threadID], let row = known[key] else { return true }
                return row.timestamp > TimeInterval(time)
            }
        }
        try Self.applyPaymentUpdates(page.paymentUpdates ?? [], to: &staged, known: &known)
        Self.storeUnread(unreadKeys, in: &staged)
        try staged.retainDeferred(page.deferred)
        guard !(page.hasMore && page.cursor == staged.cursor) else { throw InboxError.noCursorProgress }
        // Temporary preview budgets belonged to the legacy checkpoint.
        // The database retains bounded per-message evidence without discarding old previews.
        if !sqlite {
            var coverBudget = 512 * 1024
            for index in staged.messages.indices.reversed() {
                guard let count = staged.messages[index].attachedLink?.channelsCoverPacket?.count else { continue }
                if count <= coverBudget { coverBudget -= count }
                else {
                    staged.messages[index].attachedLink?.channelsCoverPacket = nil
                    known[staged.messages[index].key] = staged.messages[index]
                }
            }
            let fixedEvidence = staged.messages.reduce(0) { $0 + $1.nonQuoteAttachmentBytes - ($1.attachedForward?.shareRecord?.utf8.count ?? 0) - ($1.isLocal ? 0 : ($1.forwardRich?.evidenceBytes ?? 0)) }
            var recordBudget = max(0, InboxSnapshot.maxAttachmentEvidenceBytes - fixedEvidence)
            for i in staged.messages.indices.reversed() {
                if !staged.messages[i].isLocal, let richSize=staged.messages[i].forwardRich?.evidenceBytes {
                    if richSize<=recordBudget {recordBudget-=richSize}
                    else {staged.messages[i].forwardRich=nil;known[staged.messages[i].key]=staged.messages[i]}
                }
                guard let size = staged.messages[i].attachedForward?.shareRecord?.utf8.count else { continue }
                if size <= recordBudget { recordBudget -= size }
                else { staged.messages[i].attachedForward?.shareRecord = nil; known[staged.messages[i].key] = staged.messages[i] }
            }
            var quoteBudget = InboxSnapshot.maxEmbeddedQuoteBytes
            let directEvidence = staged.messages.reduce(0) { $0 + $1.nonQuoteAttachmentBytes }
            var quoteMediaBudget = min(512 * 1024, max(0, InboxSnapshot.maxAttachmentEvidenceBytes - directEvidence))
            for index in staged.messages.indices.reversed() {
                guard let excerpt = staged.messages[index].embeddedQuote else { continue }
                let cost = excerpt.textBudget
                if cost <= quoteBudget {
                    quoteBudget -= cost
                    if excerpt.linkBudget <= quoteBudget { quoteBudget -= excerpt.linkBudget }
                    else {
                        staged.messages[index].embeddedQuote?.link = nil
                        known[staged.messages[index].key] = staged.messages[index]
                    }
                    if excerpt.mediaBytes <= quoteMediaBudget { quoteMediaBudget -= excerpt.mediaBytes }
                    else {
                        staged.messages[index].embeddedQuote?.removeMedia()
                        known[staged.messages[index].key] = staged.messages[index]
                    }
                }
                else {
                    staged.messages[index].embeddedQuote = nil; staged.messages[index].forwardQuote = nil
                    known[staged.messages[index].key] = staged.messages[index]
                }
            }
        }
        staged.cursor = page.cursor
        try staged.validate(for: boundAccount, sqlite: sqlite, partialRows: partialRows)
    }

    func recordLocalPaymentObservation(_ update: PaymentUpdate) {
        guard isOpen, update.isValid(for: boundAccount) else { return }
        _ = edit { state in
            var observations = state.paymentObservations ?? [:]
            let key = update.indexKey
            observations[key] = observations[key].map { $0.merging(update) } ?? update
            state.paymentObservations = observations
            for index in state.messages.indices where state.messages[index].threadID == update.thread {
                if state.messages[index].applicationMessage?.paymentKey == update.key {
                    let merged = state.messages[index].applicationMessage?.paymentState.map { $0.merging(update) } ?? update
                    state.messages[index].applicationMessage?.paymentState = merged
                }
            }
        }
    }

    private static func applyPaymentUpdates(_ updates: [PaymentUpdate], to state: inout InboxSnapshot,
                                            known: inout [MessageKey: ChatMessage]) throws {
        guard updates.count <= 256, updates.allSatisfy({ $0.isValid(for: state.account) }) else {
            throw InboxError.invalidPayload
        }
        guard !updates.isEmpty || state.paymentObservations != nil else { return }
        var observations = state.paymentObservations ?? [:]
        for update in updates where state.deletedConversations?.contains(update.thread) != true {
            observations[update.indexKey] = observations[update.indexKey].map { $0.merging(update) } ?? update
        }
        for index in state.messages.indices {
            let row = state.messages[index]
            guard let key = row.applicationMessage?.paymentKey,
                  let update = observations[PaymentUpdate.indexKey(thread: row.threadID, key: key)],
                  update.thread == row.threadID,
                  TimeInterval(update.stamp) >= row.timestamp, state.recalled?.contains(row.serviceKey) != true,
                  update.kind == (row.applicationMessage?.subtype == 2000 ? .transfer : .redPacket) else { continue }
            let before = row.applicationMessage?.paymentState
            let after = before?.merging(update) ?? update
            if after != before {
                state.messages[index].applicationMessage?.paymentState = after
                known[row.key] = state.messages[index]
            }
        }
        if observations.count > 512 {
            let keep = observations.values.sorted { ($0.stamp, $0.indexKey) > ($1.stamp, $1.indexKey) }.prefix(512)
            observations = Dictionary(uniqueKeysWithValues: keep.map { ($0.indexKey, $0) })
        }
        state.paymentObservations = observations.isEmpty ? nil : observations
    }

    private static func mergeFriendRequests(_ events: [IncomingFriendEvent], into state: inout InboxSnapshot) throws {
        guard events.count <= 256 else { throw InboxError.invalidPayload }
        var byID = Dictionary(uniqueKeysWithValues: (state.friendRequests ?? []).map { ($0.id, $0) })
        for event in events {
            guard event.isValid, event.peerKey != state.account.lowercased() else { throw InboxError.invalidPayload }
            if let deleted = state.deletedFriendRequestIdentities, !deleted.isEmpty,
               let identity = event.replayIdentity, deleted.contains(identity) { continue }
            if let previous = byID[event.id] {
                guard previous.sameEvent(as: event) else { throw InboxError.conflictingReplay }
            } else { byID[event.id] = event }
        }
        state.friendRequests = Array(byID.values.sorted(by: IncomingFriendEvent.ordered).prefix(512))
        pruneFriendPackets(&state, at: Date())
    }

    private static func pruneFriendPackets(_ state: inout InboxSnapshot, at now: Date) {
        guard var events = state.friendRequests else { return }
        let grouped = Dictionary(grouping: events) { $0.peerKey ?? "" }
        let latest = Set(grouped.values.compactMap { history -> String? in
            guard let first = history.first, history.dropFirst().first?.timestamp != first.timestamp
            else { return nil }
            return first.id
        })
        let blocked = Set((state.friendAcceptances ?? []).filter {
            $0.outcome == .accepted || $0.outcome == .needsReview
        }.compactMap(\.peerKey))
        var remaining = 512 * 1024
        for i in events.indices {
            guard let packet = events[i].protectedPacket else { continue }
            let item = events[i]
            if latest.contains(item.id), item.fresh(at: now), !blocked.contains(item.peerKey ?? ""),
               packet.count <= remaining {
                remaining -= packet.count
            } else { events[i].protectedPacket = nil }
        }
        state.friendRequests = events
    }

    var incomingFriends: [IncomingFriendEvent] {
        friendRequestRows(.incoming)
    }

    func friendRequestRows(_ direction: FriendRequestDirection, query: String = "") -> [IncomingFriendEvent] {
        guard hasOpenLiveInbox else { return [] }
        let search = PeerSearchQuery(query)
        var seen = Set<String>()
        return (snapshot.friendRequests ?? []).filter { event in
            guard direction.includes(event), let key = event.peerKey, !seen.contains(key),
                  search.isEmpty || search.matches([event.peer, event.greeting])
            else { return false }
            return seen.insert(key).inserted
        }
    }

    func friendHistory(for peer: String, direction: FriendRequestDirection = .incoming) -> [IncomingFriendEvent] {
        guard hasOpenLiveInbox, let key = FriendDiscovery.targetKey(peer) else { return [] }
        return (snapshot.friendRequests ?? []).filter { $0.peerKey == key && direction.includes($0) }
    }

    func friendHistoryDeletion(for peer: String) -> FriendHistoryDeletion? {
        guard hasOpenLiveInbox, let key = FriendDiscovery.targetKey(peer) else { return nil }
        let rows = friendHistory(for: key, direction: .all)
        guard !rows.isEmpty else { return nil }
        return .init(account: boundAccount, peerKey: key, versions: rows.map(FriendAcceptanceSelection.init))
    }

    @MainActor
    func deleteFriendHistory(_ reviewed: FriendHistoryDeletion) -> FriendHistoryDeletionResult {
        guard hasOpenLiveInbox, reviewed.account == boundAccount,
              friendHistoryDeletion(for: reviewed.peerKey) == reviewed else { return .changed }
        if let record = friendAcceptance(for: reviewed.peerKey), activeAcceptances.contains(record.operation) {
            return .accepting
        }
        let rows = friendHistory(for: reviewed.peerKey, direction: .all)
        var deleted = snapshot.deletedFriendRequestIdentities ?? []
        deleted.formUnion(rows.compactMap(\.replayIdentity))
        // Do not evict older markers: that could bring a deleted approval
        // ticket back on a later overlapping sync page.
        guard deleted.count <= InboxSnapshot.maxDeletedFriendRequestIdentities else { return .replayLimit }
        guard edit({ state in
            state.deletedFriendRequestIdentities = deleted
            state.friendRequests?.removeAll { $0.peerKey == reviewed.peerKey }
        }) else { return .storageUnavailable }
        return .deleted
    }

    func friendAcceptance(for peer: String) -> FriendAcceptanceRecord? {
        guard let key = FriendDiscovery.targetKey(peer) else { return nil }
        return snapshot.friendAcceptances?.first(where: { $0.peerKey == key })
    }

    private func isCurrentFriendRequest(_ event: IncomingFriendEvent, now: Date) -> Bool {
        guard let key = event.peerKey, event.eligible, event.incoming, event.isValid,
              event.fresh(at: now), event.protectedPacket != nil else { return false }
        let matches = (snapshot.friendRequests ?? []).lazy.filter { $0.peerKey == key }.prefix(2)
        return matches.first == event && matches.dropFirst().first?.timestamp != event.timestamp
    }

    func canAcceptFriend(_ event: IncomingFriendEvent, now: Date = Date()) -> Bool {
        source == nil && isOpen && isCurrentFriendRequest(event, now: now) &&
            friendAcceptance(for: event.peer)?.outcome.blocksAnotherRequest != true
    }

    func reviewedFriendRequest(_ selection: FriendAcceptanceSelection) -> IncomingFriendEvent? {
        guard hasOpenLiveInbox,
              let row = snapshot.friendRequests?.first(where: { FriendAcceptanceSelection($0) == selection }),
              friendAcceptance(for: row.peer)?.matches(row) != true,
              canAcceptFriend(row) else { return nil }
        return row
    }

    func ownsPendingAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent) -> Bool {
        source == nil && activeAcceptances.contains(record.operation) && record.matches(request) &&
            record.outcome == .submitting && friendAcceptance(for: request.peer) == record &&
            isCurrentFriendRequest(request, now: Date())
    }

    @MainActor
    func acceptFriend(_ frozen: IncomingFriendEvent, privacy: FriendPrivacy,
                      using driver: any FriendAcceptanceDriver, now: Date = Date()) async -> FriendRequestOutcome {
        guard !Task.isCancelled, driver.account == boundAccount,
              activeAcceptances.isEmpty, let peer = frozen.peerKey, canAcceptFriend(frozen, now: now)
        else { return .notSubmitted }
        let record = FriendAcceptanceRecord(peer: frozen.peer, serverID: frozen.serverID,
                                            sourceHash: frozen.sourceHash, operation: UUID().uuidString.lowercased(),
                                            outcome: .submitting)
        guard edit({ state in
            state.friendAcceptances = [record] + (state.friendAcceptances ?? []).filter { $0.peerKey != peer }
        }) else { return .notSubmitted }
        activeAcceptances.insert(record.operation)
        defer { activeAcceptances.remove(record.operation) }
        let outcome = await driver.submitFriendAcceptance(record, request: frozen, privacy: privacy)
        let settled: FriendRequestOutcome = outcome == .submitting ? .needsReview : outcome
        let written = edit { state in
            if let i = state.friendAcceptances?.firstIndex(of: record) {
                state.friendAcceptances?[i].outcome = settled
                Self.pruneFriendPackets(&state, at: now)
            }
        }
        return written ? settled : .needsReview
    }

    private static func markRecalled(_ keys: Set<MessageKey>, in state: inout InboxSnapshot) {
        var markers = state.recalled ?? []
        markers.formUnion(keys)
        state.recalled = markers
        state.recallAttempts?.removeAll { keys.contains($0.key) }
        state.messages.removeAll { row in
            row.patNotice != nil && keys.contains(row.serviceKey)
        }
        for i in state.messages.indices {
            if state.messages[i].quoteKey.map(keys.contains) == true {
                state.messages[i].embeddedQuote = nil; state.messages[i].forwardQuote = nil
            }
        }
    }

    func isRecalled(_ key: MessageKey) -> Bool { snapshot.recalled?.contains(key) == true }

    /// This lookup is for the read-only conversation presentation, not for
    /// creating another quote, a retry, or a download request.
    func retainedRecalledMessage(_ key: MessageKey) -> ChatMessage? {
        guard canReadLocalThread(key.threadID), let row = storedRow(key),
              row.key == key, isRecalled(row.serviceKey) else { return nil }
        return row
    }

    /// A canonical sync row may replace the bubble, but only an accepted
    /// local send supplies the source identity expected by the recall command.
    func recallTarget(_ key: MessageKey, cachedOnly: Bool = false) -> RecallTarget? {
        guard source == nil, isOpen,
              let row = storedRow(key, cachedOnly: cachedOnly), row.outgoing, row.callHistory == nil,
              !isRecalled(row.serviceKey),
              !((snapshot.recallAttempts ?? []).contains { $0.key == row.serviceKey }),
              let delivery = recallSource(row.serviceKey, cachedOnly: cachedOnly) else { return nil }
        return .init(key: row.serviceKey, source: delivery)
    }

    private func recallSource(_ key: MessageKey, cachedOnly: Bool = false) -> TextDelivery? {
        guard TextDelivery.validServerID(key.serverOrLocalID),
              !key.threadID.isEmpty, key.threadID.utf8.count <= 256,
              !key.threadID.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
              }),
              !(storedRow(key, cachedOnly: cachedOnly).map { !$0.isLocal && !$0.outgoing } ?? false)
        else { return nil }
        let matches = serviceRows(key, cachedOnly: cachedOnly).lazy.filter { $0.isLocal && $0.outgoing && $0.serviceKey == key }
            .compactMap(\.delivery).filter {
                $0.phase == .accepted && $0.account == self.boundAccount &&
                $0.recipient == key.threadID && $0.createdAt > 0 &&
                $0.clientID != 0 && $0.clientID == TextDelivery.protocolID(for: $0.operation)
            }.prefix(2)
        return matches.count == 1 ? matches.first : nil
    }

    func displayRecall(_ key: MessageKey) -> RecallPhase? {
        guard let phase = snapshot.recallAttempts?.first(where: { $0.key == key })?.phase else { return nil }
        return phase == .submitting && !activeRecalls.contains(key) ? .needsReview : phase
    }

    enum MCPRecallAccess: Equatable {
        case eligible(MessageKey, RecallTarget)
        case recorded(RecallOutcome)
        case unavailable
    }

    func ownsPendingRecall(_ target: RecallTarget) -> Bool {
        source == nil && !isRecalled(target.key) &&
            recallSource(target.key) == target.source && activeRecalls.contains(target.key) &&
            snapshot.recallAttempts?.contains(where: {
                $0.key == target.key && $0.sourceOperation == target.source.operation && $0.phase == .submitting
            }) == true
    }

    @MainActor
    func requestRecall(_ frozen: RecallTarget, from key: MessageKey, confirmedThread: String,
                       using driver: any RecallDriver) async -> RecallOutcome {
        guard !Task.isCancelled, driver.account == boundAccount, key.threadID == confirmedThread,
              frozen.key.threadID == confirmedThread, recallTarget(key) == frozen, activeRecalls.isEmpty,
              sqliteInbox != nil || (snapshot.recalled?.count ?? 0) < InboxSnapshot.maxMessages else { return .notSubmitted }
        let attempt = RecallAttempt(key: frozen.key, sourceOperation: frozen.source.operation, phase: .submitting)
        guard edit({ state in
            var attempts = state.recallAttempts ?? []
            attempts.append(attempt)
            state.recallAttempts = attempts
        }) else { return .notSubmitted }
        activeRecalls.insert(frozen.key)
        defer { activeRecalls.remove(frozen.key) }
        let outcome = await driver.recall(frozen, confirmedThread: confirmedThread)
        if isRecalled(frozen.key) { return .accepted }
        guard let i = snapshot.recallAttempts?.firstIndex(of: attempt) else { return .needsReview }
        if outcome == .accepted, let sqliteInbox, let inboxGeneration, !receiveCommitInProgress {
            do {
                var next = snapshot.metadata()
                let affected: Set<String> = [frozen.key.threadID]
                next.messages = try sqliteInbox.syncSelection(keys: [], recalls: [frozen.key], threads: [],
                                                               account: boundAccount, generation: inboxGeneration).rows
                Self.markRecalled([frozen.key], in: &next)
                try next.validate(for: boundAccount, sqlite: true, partialRows: true)
                let written = try sqliteInbox.saveChanges(next, rows: next.messages, generation: inboxGeneration,
                                                           newlyRecalled: [frozen.key])
                let delta = try? sqliteInbox.changedSummaries(threads: affected, account: boundAccount, generation: written)
                publishSQLiteCommit(next, database: sqliteInbox, generation: written, affected: affected, summaries: delta)
                return .accepted
            } catch {
                // Preserve the existing emergency in-memory recall path when the
                // disk cannot record an already accepted recall.
            }
        }
        var next = snapshot
        switch outcome {
        case .accepted:
            Self.markRecalled([frozen.key], in: &next)
        case .rejected:
            next.recallAttempts?[i].phase = .rejected
        case .notSubmitted:
            next.recallAttempts?[i].phase = .notSubmitted
        case .needsReview:
            next.recallAttempts?[i].phase = .needsReview
        }
        do { try commitRecallProjection(next); return outcome }
        catch {
            status = .failed
            // Show the authenticated status even if the disk is full.
            // The on-disk pending claim still prevents sending again.
            if outcome == .accepted {
                next.localRecallHistory = snapshot.localRecallHistory
                snapshot = next
                return .accepted
            }
            return .needsReview
        }
    }

    private func commit(_ next: InboxSnapshot) throws {
        guard !receiveCommitInProgress else { throw InboxError.conflictingReplay }
        if let sqliteInbox {
            if next.sharesMessages(with: snapshot) {
                try next.metadata().validate(for: boundAccount, sqlite: true, partialRows: true)
            } else {
                _ = try snapshot.checkedMessages()
                try next.validate(for: boundAccount, sqlite: true)
            }
            guard let generation = inboxGeneration else { throw InboxError.invalidSnapshot }
            do {
                let committed = try sqliteInbox.save(next, replacing: snapshot, generation: generation)
                inboxGeneration = committed
                if storageSpaceShortage && status == .storageLimit {
                    status = next.syncContinuation == nil ? .ready : .continuing(0)
                }
                storageSpaceShortage = false
                metadataOnlyChange = next.sharesMessages(with: snapshot)
                snapshot = sqliteInbox.deferHistory(next, generation: committed)
                metadataOnlyChange = false
                return
            } catch InboxError.noSpace {
                storageSpaceShortage = true
                status = .storageLimit
                throw InboxError.noSpace
            }
        } else {
            try next.validate(for: boundAccount)
            guard let disk else { throw InboxError.invalidSnapshot }
            try disk.save(JSONEncoder().encode(next))
        }
        snapshot = next
    }

    /// Snapshot retention is optional; it must not obstruct the underlying
    /// recall or cursor commit when the account inbox is at its size limit.
    private func commitRecallProjection(_ next: InboxSnapshot) throws {
        do { try commit(next) }
        catch InboxError.overLimit {
            guard next.localRecallHistory != snapshot.localRecallHistory else { throw InboxError.overLimit }
            var withoutNewCopies = next
            withoutNewCopies.localRecallHistory = snapshot.localRecallHistory
            try commit(withoutNewCopies)
        }
    }

    @discardableResult
    private func edit(_ update: (inout InboxSnapshot) -> Void) -> Bool {
        guard isOpen, !receiveCommitInProgress else { return false }
        var next = snapshot
        update(&next)
        guard next != snapshot else { return true }
        do { try commit(next); return true }
        catch InboxError.noSpace { return false }
        catch { status = .failed; return false }
    }

    private static func exactUnread(in state: InboxSnapshot) -> Set<MessageKey> {
        if let ledger = state.unreadMessageKeys { return ledger }
        if state.unread.isEmpty { return [] }
        // Older snapshots stored counts only; they counted each appended
        // incoming row once and only allowed whole-thread clearing.
        var remaining = state.unread
        var keys = Set<MessageKey>()
        for row in state.messages.reversed() where !row.outgoing && !row.isLocal && !row.isSystemNotice {
            if let count = remaining[row.threadID], count > 0 {
                keys.insert(row.key)
                remaining[row.threadID] = count - 1
            }
        }
        return keys
    }

    private static func storeUnread(_ keys: Set<MessageKey>, in state: inout InboxSnapshot) {
        if !keys.isEmpty || state.unreadMessageKeys != nil || !state.unread.isEmpty {
            state.unreadMessageKeys = keys
        }
        state.unread = Dictionary(grouping: keys, by: \.threadID).mapValues(\.count)
    }

    /// Visibility acknowledgements are exact message keys, never a conversation-wide cutoff.
    func retainedMoments() async throws -> [SQLiteInbox.LocalRecord] {
        guard isOpen, let sqliteInbox else { throw InboxError.missingDatabase }
        let owner = boundAccount
        let rows = try await Task.detached(priority: .userInitiated) { try sqliteInbox.momentsRecords(owner) }.value
        guard isOpen, boundAccount == owner else { throw InboxError.conflictingReplay }
        return rows
    }
    func persistMoments(_ rows: [(SQLiteInbox.LocalRecord, Int64)]) async throws {
        guard isOpen, let sqliteInbox else { throw InboxError.missingDatabase }
        let owner = boundAccount
        try await Task.detached(priority: .utility) { try sqliteInbox.upsertMoments(owner, rows: rows) }.value
        guard isOpen, boundAccount == owner else { throw InboxError.conflictingReplay }
    }
    func deleteMoments(_ ids: [String]) async throws {
        guard !ids.isEmpty, isOpen, let sqliteInbox else { return }
        let owner = boundAccount
        try await Task.detached(priority: .utility) { try sqliteInbox.deleteMoments(owner, ids: ids) }.value
        guard isOpen, boundAccount == owner else { throw InboxError.conflictingReplay }
    }

    func isUnreadMessage(_ key: MessageKey) -> Bool { Self.exactUnread(in: snapshot).contains(key) }

    @discardableResult
    func markVisibleMessageRead(_ key: MessageKey) -> Bool {
        guard isOpen, isUnreadMessage(key),
              let row = storedRow(key), !row.outgoing, !row.isLocal, !row.isSystemNotice else { return false }
        if receiveCommitInProgress { deferredVisibleReads.insert(key); return false }
        return edit { state in
            Self.storeUnread(Self.exactUnread(in: state).subtracting([key]), in: &state)
        }
    }

    func markRead(_ id: String) {
        guard unread(in: id) > 0 else { return }
        if receiveCommitInProgress { deferredLocalRead.insert(id); return }
        edit { state in
            Self.storeUnread(Self.exactUnread(in: state).filter { $0.threadID != id }, in: &state)
        }
    }

    func conversationReadBoundary(_ id: String) -> ConversationReadBoundary? {
        guard source == nil, id != Chat.fileTransferID, canMessageIdentity(id), ConversationReadBoundary.validThread(id) else { return nil }
        if let sqliteInbox, let inboxGeneration {
            return try? sqliteInbox.readBoundary(thread: id, account: boundAccount, generation: inboxGeneration)
        }
        var newest: ConversationReadBoundary?
        for row in snapshot.messages where row.threadID == id && !row.isLocal && !row.isSystemNotice {
            guard let seconds = UInt32(exactly: row.timestamp) else { continue }
            let option = ConversationReadBoundary(thread: id, serverID: row.id, throughTime: seconds)
            // Same-second rows use authenticated append order, not server IDs.
            if option.valid(own: boundAccount) && seconds >= (newest?.throughTime ?? 0) { newest = option }
        }
        return newest
    }

    func lastConversationRead(_ id: String) -> ConversationReadAttempt? { snapshot.readAttempts?[id] }

    func ownsConversationRead(_ attempt: ConversationReadAttempt) -> Bool {
        source == nil && activeConversationRead == attempt && lastConversationRead(attempt.boundary.thread) == attempt &&
            attempt.status == .submitting && conversationReadBoundary(attempt.boundary.thread) == attempt.boundary
    }

    @MainActor
    func syncConversationRead(_ boundary: ConversationReadBoundary, confirmedThread: String,
                              permitted: () -> Bool = { true },
                              using driver: any ConversationReadDriver) async -> ConversationReadStatus {
        let id = boundary.thread
        guard !Task.isCancelled, permitted(), source == nil, activeConversationRead == nil, driver.account == boundAccount,
              id == confirmedThread, conversationReadBoundary(id) == boundary,
              (snapshot.readAttempts?.count ?? 0) < 8_000 || lastConversationRead(id) != nil
        else { return .notSubmitted }
        let previous = lastConversationRead(id)
        if let previous, previous.boundary.throughTime >= boundary.throughTime,
           !(previous.boundary == boundary && previous.status == .notSubmitted) {
            return previous.status == .submitting ? .needsReview : previous.status
        }
        let operation = previous.flatMap { $0.boundary == boundary ? $0.operation : nil }
            ?? UUID().uuidString.lowercased()
        let attempt = ConversationReadAttempt(operation: operation, boundary: boundary, status: .submitting)
        let unreadKeys = Self.exactUnread(in: snapshot)
        let covered: Set<MessageKey>
        if let sqliteInbox, let inboxGeneration {
            guard let scoped = try? sqliteInbox.coveredUnread(unreadKeys, thread: id, through: boundary.throughTime,
                                                               account: boundAccount, generation: inboxGeneration)
            else { return .notSubmitted }
            covered = scoped
        } else {
            covered = Set(snapshot.messages.lazy.filter {
                $0.threadID == id && $0.timestamp <= TimeInterval(boundary.throughTime)
            }.map(\.key))
        }
        guard edit({ state in
            var reads = state.readAttempts ?? [:]
            reads[id] = attempt
            state.readAttempts = reads
            var cutoffs = state.readCutoffs ?? [:]
            if cutoffs[id] != nil || cutoffs.count < 8_000 {
                cutoffs[id] = max(cutoffs[id] ?? 0, boundary.throughTime)
                state.readCutoffs = cutoffs
            }
            Self.storeUnread(unreadKeys.subtracting(covered), in: &state)
        }) else { return .notSubmitted }
        activeConversationRead = attempt
        defer { activeConversationRead = nil }
        let outcome = await driver.submitConversationRead(attempt).checked(for: attempt)
        let saved = edit { $0.readAttempts?[id]?.status = outcome.status }
        return saved ? outcome.status : .needsReview
    }

    func togglePin(_ id: String) {
        guard chats.contains(where: { $0.id == id }) else { return }
        edit {
            if !$0.pinned.insert(id).inserted {
                $0.pinned.remove(id)
            } else {
                $0.deletedConversations?.remove(id)
            }
        }
    }

    @discardableResult
    func appendLocal(_ input: String, to threadID: String) -> Bool {
        let body = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body.utf8.count <= 4096,
              chats.contains(where: { $0.id == threadID }),
              canReserveSendSlots() else { return false }
        return edit { state in
            state.messages.append(.init(
                id: "local-" + UUID().uuidString, threadID: threadID, body: body,
                outgoing: true, timestamp: Date().timeIntervalSince1970
            ))
        }
    }

    /// Save both body and operation ID before any submit path is available.
    func savedComposerDraft(in thread: String) -> SavedComposerDraft? {
        guard isOpen else { return nil }
        return snapshot.composerDrafts?[thread]
    }

    func writeComposerDraft(_ input: ConversationComposerDraft, in thread: String,
                            expectedRevision: UUID?) -> ComposerDraftWrite {
        guard isOpen, canMessageIdentity(thread) else { return .unavailable }
        let current = savedComposerDraft(in: thread)
        guard current?.revision == expectedRevision else { return .stale }
        if current?.input == input || (current == nil && input.isEmpty) { return .saved(current) }
        guard input.isEmpty || input.valid(for: thread) else { return .unavailable }
        let replacement: SavedComposerDraft? = input.isEmpty ? nil : .init(revision: UUID(), input: input)
        if replacement != nil, current == nil, (snapshot.composerDrafts?.count ?? 0) >= InboxSnapshot.maxComposerDrafts {
            return .unavailable
        }
        let saved = edit { state in
            if let replacement {
                if state.composerDrafts == nil { state.composerDrafts = [:] }
                state.composerDrafts?[thread] = replacement
            } else {
                state.composerDrafts?.removeValue(forKey: thread)
            }
        }
        return saved ? .saved(replacement) : .unavailable
    }

    func enqueueText(
        _ input: String, to recipient: String, quoting target: MessageKey? = nil,
        mentioning ids: [String] = [], mentionEveryone: Bool = false,
        consuming draft: ComposerDraftConsumption = .unchanged, now: Date = Date()
    ) -> MessageKey? {
        guard source != nil || !PrivateThread(account: boundAccount, peer: recipient).enabled else { return nil }
        if case .editor(let expectedRevision) = draft,
           savedComposerDraft(in: recipient)?.revision != expectedRevision { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, permitsMentions(ids, in: recipient, everyone: mentionEveryone) else { return nil }
        let members = ids.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: mentionChoices(recipient).map { ($0.id, $0) })
        let prefix = mentionEveryone ? MentionScope.everyonePrefix :
            ids.compactMap { members[$0] }.map { "@" + MentionScope.displayName($0) + "\u{2005}" }.joined()
        let body = prefix + text
        let time = now.timeIntervalSince1970.rounded(.down)
        guard !body.isEmpty, !body.utf8.contains(0), body.utf8.count <= 4096,
              time.isFinite, (1...Double(UInt32.max)).contains(time),
              canMessageIdentity(recipient),
              canReserveSendSlots() else { return nil }
        if let target, target.threadID != recipient || quoteOriginal(target) == nil { return nil }
        let operation = UUID().uuidString.lowercased()
        let clientID = TextDelivery.protocolID(for: operation)
        guard clientID != 0, !snapshot.messages.contains(where: { $0.delivery?.clientID == clientID }) else { return nil }
        let record = TextDelivery(operation: operation, clientID: clientID, createdAt: UInt32(time),
                                  account: snapshot.account, recipient: recipient)
        let row = ChatMessage(id: "local-" + operation, threadID: recipient, body: body, outgoing: true,
                              timestamp: time, delivery: record, quoteServerID: target?.serverOrLocalID,
                              mentionIDs: ids.isEmpty ? nil : ids, localMentionEveryone: mentionEveryone ? true : nil)
        // Queue and draft removal are one protected write. A failed write
        // must leave both the draft and the old outbox exactly as they were.
        return edit { state in
            state.messages.append(row)
            state.deletedConversations?.remove(recipient)
            if case .editor = draft { state.composerDrafts?.removeValue(forKey: recipient) }
        } ? row.key : nil
    }

    func displayPhase(_ message: ChatMessage) -> DeliveryPhase? {
        guard let phase = message.delivery?.phase else { return nil }
        return phase == .submitting && !activeText.contains(message.key) ? .needsReview : phase
    }

    func reviewedTextContext(to recipient: String, quote: MessageKey?, memberIDs: [String], everyone: Bool) -> ReviewedTextContext? {
        guard hasOpenLiveInbox, canReadLocalThread(recipient), memberIDs.count <= 128,
              Set(memberIDs).count == memberIDs.count, !everyone || (memberIDs.isEmpty && canOfferMentionEveryone(in: recipient))
        else { return nil }
        var context = ReviewedTextContext(everyone: everyone)
        if let quote {
            guard quote.threadID == recipient, let original = quoteOriginal(quote) else { return nil }
            context.quote = original
        }
        if !memberIDs.isEmpty {
            let allowed = Dictionary(uniqueKeysWithValues: mentionChoices(recipient).map { ($0.id, $0) })
            context.members = memberIDs.compactMap { id in
                allowed[id].map { .init(id: id, displayName: MentionScope.displayName($0)) }
            }
            guard context.members.count == memberIDs.count else { return nil }
        }
        return context
    }

    func permitsReviewedTextContext(_ context: ReviewedTextContext, to recipient: String) -> Bool {
        reviewedTextContext(to: recipient, quote: context.quote?.key, memberIDs: context.ids, everyone: context.everyone) == context
    }

    @MainActor
    func queuedTextCancellation(_ key: MessageKey, in thread: String) -> QueuedTextCancellation? {
        guard isOpen, key.threadID == thread, !activeText.contains(key),
              let row = storedRow(key),
              let delivery = row.delivery, delivery.phase == .queued,
              delivery.validates(message: row, in: boundAccount), TextDelivery.canBeQueued(row) else { return nil }
        return .init(key: key, delivery: delivery)
    }

    @MainActor
    @discardableResult
    func cancelQueuedText(_ target: QueuedTextCancellation, confirmedThread: String) -> QueuedTextCancellationResult {
        // No await separates validation from durable mutation. If submission
        // acquired the row already, the frozen queued receipt no longer matches.
        guard queuedTextCancellation(target.key, in: confirmedThread) == target,
              let index = snapshot.messages.firstIndex(where: { $0.key == target.key }) else { return .noLongerQueued }
        var next = snapshot
        next.messages[index].delivery?.phase = .cancelled
        do {
            try commit(next)
            return .cancelled
        } catch {
            status = .failed
            return .storageUnavailable
        }
    }

    func failedTextRetry(_ key: MessageKey) -> FailedTextRetry? {
        guard hasOpenLiveInbox, canReadLocalThread(key.threadID), !activeText.contains(key), !isRecalled(key),
              let row = storedRow(key),
              let delivery = row.delivery, delivery.retryOperation == nil,
              delivery.validates(message: row, in: boundAccount), delivery.isDefinitivelyFailedUserText(row),
              let context = reviewedTextContext(to: key.threadID, quote: row.quoteKey, memberIDs: row.mentionIDs ?? [],
                                           everyone: row.localMentionEveryone == true),
              row.body.hasPrefix(context.render("")) else { return nil }
        // The existing @ prefix must still agree with the verified roster.
        // Never strip or synthesize mentions as a retry fallback.
        return .init(key: key, original: delivery, body: row.body, context: context)
    }

    func failedFileRetry(_ key: MessageKey) -> FailedFileRetry? {
        guard hasOpenLiveInbox, canReadLocalThread(key.threadID), !activeText.contains(key), !isRecalled(key),
              let row = storedRow(key), let file = row.attachedFile,
              let delivery = row.delivery, delivery.retryOperation == nil,
              delivery.validates(message: row, in: boundAccount),
              let sha = delivery.failedManualFileDigest(row) else { return nil }
        return .init(key: key, original: delivery, file: file, sha256: sha)
    }

    func failedPictureRetry(_ key: MessageKey) -> FailedPictureRetry? {
        guard hasOpenLiveInbox, canReadLocalThread(key.threadID), !activeText.contains(key), !isRecalled(key),
              let row = storedRow(key), let delivery = row.delivery,
              delivery.retryOperation == nil, delivery.validates(message: row, in: boundAccount),
              let digest = delivery.failedManualPictureFingerprint(row) else { return nil }
        return .init(key: key, original: delivery, fingerprint: digest, originalSource: row.originalPhotoSource)
    }

    func failedVideoRetry(_ key: MessageKey) -> FailedVideoRetry? {
        guard hasOpenLiveInbox, canReadLocalThread(key.threadID), !activeText.contains(key), !isRecalled(key),
              let row = storedRow(key), let delivery = row.delivery,
              delivery.retryOperation == nil, delivery.validates(message: row, in: boundAccount),
              let video = row.attachedVideo, let digest = delivery.failedManualVideoFingerprint(row) else { return nil }
        return .init(key: key, original: delivery, video: video, fingerprint: digest)
    }

    @MainActor
    func ownsCompletedUploadSubmission(_ intent: TextDelivery, reviewed: FailedFileRetry) -> Bool {
        var claimed = reviewed.original
        claimed.phase = .submitting
        claimed.completedUploadPending = nil
        return hasOpenLiveInbox && canReadLocalThread(reviewed.key.threadID) &&
            reviewed.original.completedUploadPending == true && activeText.contains(reviewed.key) &&
            intent == claimed && snapshot.messages.contains {
                $0.key == reviewed.key && $0.delivery == claimed && $0.attachedFile == reviewed.file
            }
    }

    /// Resume the original, explicitly confirmed operation. No new ID, raw
    /// attachment bytes or upload material can enter this call.
    @MainActor
    func resumeCompletedUpload(_ reviewed: FailedFileRetry, confirmedRecipient: String, permitted: () -> Bool,
                               submit: (TextDelivery) async -> TextSubmissionOutcome) async -> FailedSendRetryResult {
        guard !Task.isCancelled, permitted(), confirmedRecipient == reviewed.key.threadID,
              reviewed.original.completedUploadPending == true, failedFileRetry(reviewed.key) == reviewed,
              let index = snapshot.messages.firstIndex(where: { $0.key == reviewed.key })
        else { return .noLongerEligible }
        var claimed = reviewed.original
        claimed.phase = .submitting
        claimed.completedUploadPending = nil
        guard edit({ $0.messages[index].delivery = claimed }) else { return .storageUnavailable }
        activeText.insert(reviewed.key)
        defer { activeText.remove(reviewed.key) }
        var outcome = await submit(claimed)
        if case .accepted(let serverID) = outcome, snapshot.messages.contains(where: {
            $0.key != reviewed.key && $0.threadID == confirmedRecipient && $0.delivery?.serverID == serverID
        }) { outcome = .needsReview }
        if outcome == .simulated { outcome = .needsReview }
        guard let current = snapshot.messages.firstIndex(where: { $0.key == reviewed.key && $0.delivery == claimed }) else {
            return .attempt(reviewed.key, .needsReview)
        }
        claimed.finish(outcome)
        let saved = edit { state in
            state.messages[current].delivery = claimed
        }
        return .attempt(reviewed.key, saved ? claimed.phase : .needsReview)
    }

    @MainActor
    func ownsFileRetry(_ delivery: TextDelivery, file: PickedOutgoingFile, reviewed: FailedFileRetry) -> Bool {
        let key = MessageKey(threadID: reviewed.key.threadID, serverOrLocalID: "local-" + delivery.operation)
        var parent = reviewed.original
        parent.retryOperation = delivery.operation
        return hasOpenLiveInbox && canReadLocalThread(key.threadID) && activeText.contains(key) &&
            delivery.account == boundAccount && delivery.recipient == key.threadID && delivery.phase == .submitting &&
            reviewed.matches(file) && !isRecalled(reviewed.key) &&
            snapshot.messages.contains { $0.key == reviewed.key && $0.delivery == parent && $0.attachedFile == reviewed.file } &&
            snapshot.messages.contains { $0.key == key && $0.delivery == delivery && $0.attachedFile == reviewed.file }
    }

    @MainActor
    func submitReviewedFileRetry(_ reviewed: FailedFileRetry, selected: PickedOutgoingFile, confirmedRecipient: String,
                                 permitted: () -> Bool, using driver: any FileSubmissionDriver & DiskFileSubmissionDriver,
                                 now: Date = .now, privateSubmit: ((FileSubmission) async -> TextSubmissionOutcome)? = nil) async -> FailedSendRetryResult {
        guard !Task.isCancelled, permitted(), driver.account == boundAccount,
              confirmedRecipient == reviewed.key.threadID, failedFileRetry(reviewed.key) == reviewed,
              reviewed.matches(selected) else { return .noLongerEligible }
        guard canReserveSendSlots() else { return .noCapacity }
        let result = await performMediaSend(to: confirmedRecipient, confirmed: confirmedRecipient, account: driver.account,
            media: .file(selected.summary, manualDigest: selected.sha256), now: now, retrying: .file(reviewed), preview: .file(selected), privateMessage: privateSubmit != nil) { record in
            guard !Task.isCancelled, permitted(), self.ownsFileRetry(record, file: selected, reviewed: reviewed)
            else { return .notSubmitted }
            switch selected {
            case .ordinary(let file):
                let submission = FileSubmission(delivery: record, file: file, confirmedRecipient: confirmedRecipient)
                if let privateSubmit { return await privateSubmit(submission) }
                return await driver.submitFile(submission)
            case .disk(let file):
                return await driver.submitDiskFile(.init(delivery: record, file: file, confirmedRecipient: confirmedRecipient))
            }
        }
        return mediaRetryResult(result, parent: reviewed.key)
    }

    @MainActor
    func ownsPictureRetry(_ intent: PictureSubmission, reviewed: FailedPictureRetry) -> Bool {
        var parent = reviewed.original
        parent.retryOperation = intent.delivery.operation
        return intent.confirmedRecipient == reviewed.key.threadID &&
            intent.delivery.manualPictureFingerprint == reviewed.fingerprint &&
            intent.picture.originalSource == reviewed.originalSource && (intent.picture.original?.staging.ready ?? true) &&
            ownsPendingPicture(intent) && canReadLocalThread(reviewed.key.threadID) && !isRecalled(reviewed.key) &&
            snapshot.messages.contains {
                $0.key == reviewed.key && $0.delivery == parent && $0.originalPhotoSource == reviewed.originalSource
            }
    }

    @MainActor
    func submitReviewedPictureRetry(_ reviewed: FailedPictureRetry, selected: OutgoingPicture,
                                    confirmedRecipient: String, permitted: () -> Bool,
                                    using driver: any PictureSubmissionDriver, now: Date = .now) async -> FailedSendRetryResult {
        guard !Task.isCancelled, permitted(), driver.account == boundAccount,
              confirmedRecipient == reviewed.key.threadID, failedPictureRetry(reviewed.key) == reviewed,
              reviewed.matches(selected) else { return .noLongerEligible }
        guard canReserveSendSlots() else { return .noCapacity }
        let result = await performMediaSend(to: confirmedRecipient, confirmed: confirmedRecipient, account: driver.account,
            media: .picture(selected.originalSource, fingerprint: reviewed.fingerprint), now: now,
            retrying: .picture(reviewed), preview: .picture(selected)) { record in
            let intent = PictureSubmission(delivery: record, picture: selected, confirmedRecipient: confirmedRecipient)
            guard !Task.isCancelled, permitted(), self.ownsPictureRetry(intent, reviewed: reviewed) else { return .notSubmitted }
            return await driver.submitPicture(intent)
        }
        return mediaRetryResult(result, parent: reviewed.key)
    }

    @MainActor
    func ownsVideoRetry(_ intent: VideoSubmission, reviewed: FailedVideoRetry) -> Bool {
        var parent = reviewed.original
        parent.retryOperation = intent.delivery.operation
        return intent.confirmedRecipient == reviewed.key.threadID &&
            intent.delivery.manualVideoFingerprint == reviewed.fingerprint && reviewed.matches(intent.video) &&
            ownsPendingVideo(intent) && canReadLocalThread(reviewed.key.threadID) && !isRecalled(reviewed.key) &&
            snapshot.messages.contains {
                $0.key == reviewed.key && $0.delivery == parent && $0.attachedVideo == reviewed.video
            }
    }

    @MainActor
    func submitReviewedVideoRetry(_ reviewed: FailedVideoRetry, selected: OutgoingVideo,
                                  confirmedRecipient: String, permitted: () -> Bool,
                                  using driver: any VideoSubmissionDriver, now: Date = .now) async -> FailedSendRetryResult {
        guard !Task.isCancelled, permitted(), driver.account == boundAccount,
              confirmedRecipient == reviewed.key.threadID, failedVideoRetry(reviewed.key) == reviewed,
              reviewed.matches(selected) else { return .noLongerEligible }
        guard canReserveSendSlots() else { return .noCapacity }
        let result = await performMediaSend(to: confirmedRecipient, confirmed: confirmedRecipient, account: driver.account,
            media: .video(selected.summary, fingerprint: reviewed.fingerprint), now: now, retrying: .video(reviewed), preview: .video(selected)) { record in
            let intent = VideoSubmission(delivery: record, video: selected, confirmedRecipient: confirmedRecipient)
            guard !Task.isCancelled, permitted(), self.ownsVideoRetry(intent, reviewed: reviewed) else { return .notSubmitted }
            return await driver.submitVideo(intent)
        }
        return mediaRetryResult(result, parent: reviewed.key)
    }

    private func mediaRetryResult(_ result: MediaSendResult, parent: MessageKey) -> FailedSendRetryResult {
        guard let operation = snapshot.messages.first(where: { $0.key == parent })?.delivery?.retryOperation else {
            return .storageUnavailable
        }
        let key = MessageKey(threadID: parent.threadID, serverOrLocalID: "local-" + operation)
        if case .recorded(let phase) = result { return .attempt(key, phase) }
        return .attempt(key, .needsReview)
    }

    @MainActor
    func ownsTextRetry(_ intent: TextSubmission, reviewed: FailedTextRetry) -> Bool {
        let key = MessageKey(threadID: reviewed.key.threadID, serverOrLocalID: "local-" + intent.delivery.operation)
        var parent = reviewed.original
        parent.retryOperation = intent.delivery.operation
        return hasOpenLiveInbox && canReadLocalThread(key.threadID) && activeText.contains(key) &&
            intent.delivery.account == boundAccount && intent.delivery.recipient == key.threadID &&
            intent.delivery.phase == .submitting && intent.confirmedRecipient == key.threadID &&
            intent.body == reviewed.body && intent.quote == reviewed.context.quote &&
            intent.mentions == reviewed.context.ids && intent.mentionEveryone == reviewed.context.everyone &&
            permitsReviewedTextContext(reviewed.context, to: key.threadID) && !isRecalled(reviewed.key) &&
            snapshot.messages.contains { $0.key == reviewed.key && $0.delivery == parent && $0.body == reviewed.body } &&
            snapshot.messages.contains { $0.key == key && $0.delivery == intent.delivery && $0.body == reviewed.body }
    }

    @MainActor
    func submitReviewedTextRetry(_ reviewed: FailedTextRetry, confirmedRecipient: String, permitted: () -> Bool,
                                 using driver: any TextSubmissionDriver, now: Date = .now) async -> FailedSendRetryResult {
        let time = now.timeIntervalSince1970.rounded(.down)
        guard !Task.isCancelled, permitted(), driver.account == boundAccount, confirmedRecipient == reviewed.key.threadID,
              failedTextRetry(reviewed.key) == reviewed,
              let index = snapshot.messages.firstIndex(where: { $0.key == reviewed.key }),
              time.isFinite, (1...Double(UInt32.max)).contains(time) else { return .noLongerEligible }
        guard canReserveSendSlots() else { return .noCapacity }
        let operation = UUID().uuidString.lowercased()
        let clientID = TextDelivery.protocolID(for: operation)
        guard clientID != 0, !snapshot.messages.contains(where: { $0.delivery?.clientID == clientID }) else {
            return .storageUnavailable
        }
        let context = reviewed.context
        let delivery = TextDelivery(operation: operation, clientID: clientID, createdAt: UInt32(time),
                                    account: boundAccount, recipient: confirmedRecipient, phase: .submitting)
        let row = ChatMessage(id: "local-" + operation, threadID: confirmedRecipient, body: reviewed.body,
                              outgoing: true, timestamp: time, delivery: delivery,
                              quoteServerID: context.quote?.key.serverOrLocalID,
                              mentionIDs: context.ids.isEmpty ? nil : context.ids,
                              localMentionEveryone: context.everyone ? true : nil)
        guard edit({ state in
            state.messages[index].delivery?.retryOperation = operation
            state.messages.append(row)
        }) else { return .storageUnavailable }
        let durable = await deliverPreparedText(row.key, intent: .init(delivery: delivery, body: row.body,
            confirmedRecipient: confirmedRecipient, quote: context.quote,
            mentions: context.ids, mentionEveryone: context.everyone), using: driver)
        let final = durable ? snapshot.messages.first(where: { $0.key == row.key }).flatMap(displayPhase) : nil
        return .attempt(row.key, final ?? .needsReview)
    }

    func localSendTasks(in thread: String? = nil) -> [LocalSendTask] {
        guard isOpen else { return [] }
        let synced = syncedMessagesByKey
        return snapshot.messages.lazy.compactMap { row -> LocalSendTask? in
            guard thread == nil || row.threadID == thread else { return nil }
            return self.localSendTask(row, synced: synced)
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.key.serverOrLocalID > $1.key.serverOrLocalID
        }
    }

    private func localSendTask(_ row: ChatMessage, synced: [MessageKey: ChatMessage]) -> LocalSendTask? {
        guard row.isLocal, row.outgoing, let delivery = row.delivery, delivery.account == boundAccount,
              delivery.recipient == row.threadID, let phase = displayPhase(row) else { return nil }
        let recalled = isRecalled(row.serviceKey)
        let matchedInMemory = synced[row.serviceKey].map { Self.matchesSendProjection(row, $0) } == true
        let matchedInSQLite = !matchedInMemory && !recalled && usesIndexedHistory &&
            serviceRows(row.serviceKey, cachedOnly: true).contains { !$0.isLocal && Self.matchesSendProjection(row, $0) }
        let syncedKey = !recalled && (matchedInMemory || matchedInSQLite) ? row.serviceKey : nil
        return .init(key: row.key, title: describe(row.threadID).title, kind: LocalSendTask.describe(row),
                     mediaKind: recalled ? "message" : LocalSendTask.classify(row),
                     phase: phase, date: row.date, syncedKey: syncedKey, recalled: recalled,
                     retryRecorded: delivery.retryOperation != nil)
    }

    func localSendReceipt(_ key: MessageKey) -> LocalSendReceipt? {
        guard isOpen, canReadLocalThread(key.threadID),
              let row = storedRow(key),
              let delivery = row.delivery, delivery.validates(message: row, in: boundAccount),
              LocalSendLookup.operationID(delivery.operation) != nil,
              let task = localSendTask(row, synced: syncedMessagesByKey) else { return nil }

        func related(_ candidate: ChatMessage) -> LocalSendReceipt.Related? {
            guard candidate.key != key, candidate.threadID == key.threadID,
                  let record = candidate.delivery, record.validates(message: candidate, in: boundAccount),
                  LocalSendLookup.operationID(record.operation) != nil else { return nil }
            return .init(key: candidate.key, operation: record.operation)
        }
        let parent = snapshot.messages.lazy.filter { $0.delivery?.retryOperation == delivery.operation }
            .compactMap(related).prefix(2)
        let child = delivery.retryOperation.flatMap { operation in
            snapshot.messages.first { $0.key == .init(threadID: key.threadID, serverOrLocalID: "local-" + operation) }
        }.flatMap(related)

        return .init(task: task, operation: delivery.operation, protocolClientID: delivery.clientID,
                     serverID: !task.recalled && delivery.phase == .accepted ? delivery.serverID : nil,
                     original: parent.count == 1 ? parent.first : nil, retry: child)
    }

    func taskDestinations(_ keys: [(MessageKey, MessageKey?)]) -> [MessageKey: (Chat, MessageKey)] {
        guard isOpen, !keys.isEmpty else { return [:] }
        let threads = Dictionary(uniqueKeysWithValues: localArchiveThreads().map { ($0.id, $0) })
        let visible = Set(visibleMessages.lazy.filter { !self.isRecalled($0.serviceKey) }.map(\.key))
        var choices: [MessageKey: (Chat, MessageKey)] = [:]
        for (key, alternate) in keys {
            guard let chat = threads[key.threadID] else { continue }
            if visible.contains(key) {
                choices[key] = (chat, key)
            } else if let alternate, alternate.threadID == key.threadID, visible.contains(alternate) {
                choices[key] = (chat, alternate)
            }
        }
        return choices
    }

    func queuedMentionsEveryone(_ key: MessageKey) -> Bool {
        snapshot.messages.contains { $0.key == key && $0.delivery?.phase == .queued && $0.localMentionEveryone == true }
    }

    func ownsPendingMentionEveryone(_ intent: TextSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return intent.mentionEveryone && intent.mentions.isEmpty && intent.delivery.phase == .submitting &&
            intent.delivery.recipient == intent.confirmedRecipient && intent.delivery.account == boundAccount &&
            canOfferMentionEveryone(in: key.threadID) && activeText.contains(key) &&
            snapshot.messages.contains {
                $0.key == key && $0.delivery == intent.delivery && $0.localMentionEveryone == true &&
                    $0.mentionIDs == nil && $0.body == intent.body &&
                    $0.quoteServerID == intent.quote?.key.serverOrLocalID
            }
    }

    /// A downstream driver sees only a matching, durably marked operation.
    /// No terminal state, including needsReview, can be submitted again.
    @MainActor
    @discardableResult
    func submitText(_ key: MessageKey, confirmedRecipient: String, using driver: any TextSubmissionDriver) async -> Bool {
        guard !Task.isCancelled, driver.account == snapshot.account, key.threadID == confirmedRecipient,
              canMessageIdentity(confirmedRecipient),
              let row = storedRow(key),
              TextDelivery.canBeQueued(row), var intent = row.delivery, intent.phase == .queued else { return false }
        let mentions = row.mentionIDs ?? []
        let mentionEveryone = row.localMentionEveryone == true
        guard permitsMentions(mentions, in: row.threadID, everyone: mentionEveryone) else {
            _ = edit { state in
                if let index = state.messages.firstIndex(where: { $0.key == key }) {
                    state.messages[index].delivery?.phase = .notSubmitted
                }
            }
            return false
        }
        let original: QuoteOriginal?
        if let serverID = row.quoteServerID {
            let origin = MessageKey(threadID: row.threadID, serverOrLocalID: serverID)
            guard let verified = quoteOriginal(origin) else {
                _ = edit { state in
                    if let index = state.messages.firstIndex(where: { $0.key == key }) {
                        state.messages[index].delivery?.phase = .notSubmitted
                    }
                }
                return false
            }
            original = verified
        } else { original = nil }
        intent.phase = .submitting
        guard edit({ state in
            if let index = state.messages.firstIndex(where: { $0.key == key }) {
                state.messages[index].delivery = intent
            }
        }) else { return false }
        return await deliverPreparedText(key, intent: .init(delivery: intent, body: row.body,
                                         confirmedRecipient: confirmedRecipient, quote: original,
                                         mentions: mentions, mentionEveryone: mentionEveryone), using: driver)
    }

    @MainActor
    private func deliverPreparedText(_ key: MessageKey, intent: TextSubmission,
                                     using driver: any TextSubmissionDriver) async -> Bool {
        activeText.insert(key)
        defer { activeText.remove(key) }
        let result = await driver.submit(intent)
        return edit { state in
            if let index = state.messages.firstIndex(where: { $0.key == key }),
               state.messages[index].delivery?.phase == .submitting {
                state.messages[index].delivery?.finish(result)
            }
        }
    }

    /// In one atomic write, commit a non-replayable operation before the driver
    /// sees the photo. A crash leaves a reviewable row, not a persisted photo.
    @MainActor
    @discardableResult
    func sendPicture(
        _ picture: OutgoingPicture, to recipient: String, confirmedRecipient: String,
        using driver: any PictureSubmissionDriver, now: Date = Date()
    ) async -> Bool {
        guard picture.original == nil || (source == nil && picture.original?.staging.ready == true)
        else { return false }
        return await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                               media: .picture(picture.originalSource, fingerprint: source == nil ? picture.retryFingerprint : nil),
                               now: now, preview: .picture(picture)) { delivery in
            await driver.submitPicture(.init(delivery: delivery, picture: picture, confirmedRecipient: confirmedRecipient))
        }
    }

    func attachmentDraft(in thread: String) -> ConversationAttachmentDraft? {
        isOpen ? attachmentDrafts[thread] : nil
    }

    @discardableResult
    func stageAttachments(_ selected: [StagedConversationAttachment], in thread: String) -> Bool {
        guard isOpen, attachmentBatchProgress == nil, canMessageIdentity(thread), !selected.isEmpty,
              let merged = ConversationAttachmentDraft((attachmentDrafts[thread]?.items ?? []) + selected),
              source == nil || merged.stagedBytes == 0 else { return false }
        let others = attachmentDrafts.filter { $0.key != thread }.values
        guard others.count < ConversationAttachmentDraft.maxThreads,
              others.reduce(merged.memoryBytes, { $0 + $1.memoryBytes }) <= ReviewedFileBatch.memoryLimit,
              others.reduce(merged.stagedBytes, { $0 + $1.stagedBytes }) <= ReviewedFileBatch.totalLimit else { return false }
        attachmentDrafts[thread] = merged
        return true
    }

    func editAttachmentDraft(in thread: String, revision: UUID, order: [UUID]) -> Bool {
        guard isOpen, canMessageIdentity(thread), attachmentBatchProgress == nil,
              let current = attachmentDrafts[thread], current.id == revision else { return false }
        if order.isEmpty {
            attachmentDrafts.removeValue(forKey: thread)
        } else {
            guard let edited = current.reviewing(order) else { return false }
            attachmentDrafts[thread] = edited
        }
        return true
    }

    func clearAttachmentDrafts() { attachmentDrafts.removeAll() }

    @MainActor
    func sendAttachmentDraft(in thread: String, revision: UUID, order: [UUID], confirmedRecipient: String,
                             using driver: any PictureSubmissionDriver & FileSubmissionDriver & VideoSubmissionDriver,
                             diskDriver: (any DiskFileSubmissionDriver)?, text: AttachmentBatchText? = nil,
                             textDriver: (any TextSubmissionDriver)? = nil, imageGroupID: String? = nil,
                             imageGroupCount: Int? = nil,
                             didQueueText: () -> Void = {},
                             permits: @escaping () -> Bool) async -> AttachmentBatchResult {
        guard let current = attachmentDraft(in: thread), current.id == revision,
              let selected = current.reviewing(order) else { return .notStarted }
        if let text {
            guard textDriver?.account == driver.account, text.input.valid(for: thread) else { return .notStarted }
        }
        var textKey: MessageKey?
        var canContinue = true
        let leadingText: (() async -> MediaSendResult)?
        if text != nil, let textDriver {
            leadingText = {
                guard permits(), !Task.isCancelled, let textKey else { return .notStarted }
                let settled = await self.submitText(textKey, confirmedRecipient: confirmedRecipient, using: textDriver)
                guard let row = self.snapshot.messages.first(where: { $0.key == textKey }), let state = row.delivery?.phase
                else { return .receiptNotSaved }
                if !settled {
                    return state == .queued || state == .notSubmitted ? .notStarted : .receiptNotSaved
                }
                if state == .accepted, let id = row.delivery?.serverID,
                   self.snapshot.messages.contains(where: { $0.key != textKey && $0.threadID == thread &&
                       $0.delivery?.serverID == id }) { return .receiptNotSaved }
                if state == .accepted || state == .simulated {
                    canContinue = permits() && !Task.isCancelled && self.attachmentDrafts[thread]?.id == selected.id
                    if canContinue { self.attachmentDrafts.removeValue(forKey: thread) }
                }
                return .recorded(state)
            }
        } else { leadingText = nil }
        return await sendStagedAttachments(selected.items, kind: .mixed, to: thread, confirmed: confirmedRecipient,
                                            account: driver.account, photo: driver, video: driver, file: driver,
                                            disk: diskDriver, imageGroupID: imageGroupID,
                                            imageGroupCount: imageGroupCount, leadingText: leadingText,
                                            permits: { canContinue && permits() }) {
            guard self.attachmentDrafts[thread]?.id == revision else { return false }
            if let text {
                guard let queued = self.enqueueText(text.input.text, to: thread, quoting: text.input.quote,
                                                    mentioning: text.input.mentions, mentionEveryone: text.input.mentionEveryone,
                                                    consuming: .editor(expectedRevision: text.composerRevision)) else { return false }
                textKey = queued
                // Keep the reviewed, unsent media while waiting on the text.
                // A fresh draft revision prevents an old confirmation replay.
                self.attachmentDrafts[thread] = selected
                didQueueText()
            } else {
                self.attachmentDrafts.removeValue(forKey: thread)
            }
            return true
        }
    }

    @MainActor
    func sendPictureBatch(_ batch: ReviewedPictureBatch, to recipient: String, confirmedRecipient: String,
                          using driver: any PictureSubmissionDriver, permits: () -> Bool) async -> AttachmentBatchResult {
        await sendStagedAttachments(batch.photos.map(StagedConversationAttachment.picture), kind: .picture,
                                    to: recipient, confirmed: confirmedRecipient, account: driver.account,
                                    photo: driver, permits: permits)
    }

    @MainActor
    func sendFileBatch(_ batch: ReviewedFileBatch, to recipient: String, confirmedRecipient: String,
                       using driver: any FileSubmissionDriver, diskDriver: (any DiskFileSubmissionDriver)?,
                       permits: () -> Bool) async -> AttachmentBatchResult {
        await sendStagedAttachments(batch.files.map(StagedConversationAttachment.file), kind: .file,
                                    to: recipient, confirmed: confirmedRecipient, account: driver.account,
                                    file: driver, disk: diskDriver, permits: permits)
    }

    private enum AttachmentBatchStep { case text, media(StagedConversationAttachment) }

    @MainActor
    private func sendStagedAttachments(_ items: [StagedConversationAttachment], kind: AttachmentBatchKind,
                                       to recipient: String, confirmed: String, account: String,
                                       photo: (any PictureSubmissionDriver)? = nil,
                                       video: (any VideoSubmissionDriver)? = nil,
                                       file: (any FileSubmissionDriver)? = nil,
                                       disk: (any DiskFileSubmissionDriver)? = nil,
                                       imageGroupID: String? = nil,
                                       imageGroupCount: Int? = nil,
                                       leadingText: (() async -> MediaSendResult)? = nil,
                                       permits: () -> Bool, claim: () -> Bool = { true }) async -> AttachmentBatchResult {
        guard items.allSatisfy({ item in
            guard item.ready, source == nil || item.stagedBytes == 0 else { return false }
            switch item {
            case .picture: return photo?.account == account
            case .video: return video?.account == account
            case .file(.ordinary): return file?.account == account
            case .file(.disk): return disk?.account == account
            }
        }) else { return .notStarted }
        var steps = items.map(AttachmentBatchStep.media)
        if leadingText != nil { steps.insert(.text, at: 0) }
        return await sendOrderedAttachments(steps, kind: kind, to: recipient, confirmed: confirmed, account: account,
                                            permits: permits, claim: claim) { step in
            guard case .media(let item) = step else { return await leadingText?() ?? .notStarted }
            guard item.ready else { return .notStarted }
            let media: LocalMedia
            let preview: SentMediaSource
            switch item {
            case .picture(let payload):
                media = .picture(payload.picture.originalSource, fingerprint: source == nil ? payload.picture.retryFingerprint : nil)
                preview = .picture(payload.picture)
            case .video(let payload):
                media = .video(payload.payload.summary, fingerprint: payload.payload.retryFingerprint)
                preview = .video(payload.payload)
            case .file(let payload):
                media = .file(payload.summary, manualDigest: payload.sha256)
                preview = .file(payload)
            }
            let itemGroupID: String?
            let itemGroupCount: Int?
            switch item {
            case .picture, .video:
                itemGroupID = imageGroupID
                itemGroupCount = imageGroupCount
            case .file:
                itemGroupID = nil
                itemGroupCount = nil
            }
            return await performMediaSend(to: recipient, confirmed: confirmed, account: account,
                                          media: media, now: .now, preview: preview,
                                          imageGroupID: itemGroupID,
                                          imageGroupCount: itemGroupCount) { delivery in
                guard permits(), !Task.isCancelled else { return .notSubmitted }
                switch item {
                case .picture(let payload):
                    guard let photo, photo.account == account else { return .notSubmitted }
                    return await photo.submitPicture(.init(delivery: delivery, picture: payload.picture,
                                                          confirmedRecipient: confirmed,
                                                          imageGroupID: itemGroupID,
                                                          imageGroupCount: itemGroupCount))
                case .video(let payload):
                    guard let video, video.account == account else { return .notSubmitted }
                    return await video.submitVideo(.init(delivery: delivery, video: payload.payload,
                                                         confirmedRecipient: confirmed,
                                                         imageGroupID: itemGroupID,
                                                         imageGroupCount: itemGroupCount))
                case .file(.ordinary(let payload)):
                    guard let file, file.account == account else { return .notSubmitted }
                    return await file.submitFile(.init(delivery: delivery, file: payload, confirmedRecipient: confirmed))
                case .file(.disk(let payload)):
                    guard let disk, disk.account == account else { return .notSubmitted }
                    return await disk.submitDiskFile(.init(delivery: delivery, file: payload, confirmedRecipient: confirmed))
                }
            }
        }
    }

    /// Attachments share the same account-local batch lock. Stop after an
    /// interrupted, rejected or uncertain item without queuing later items.
    @MainActor
    private func sendOrderedAttachments<Item>(_ items: [Item], kind: AttachmentBatchKind, to recipient: String,
                                              confirmed: String, account: String, permits: () -> Bool, claim: () -> Bool,
                                              send: (Item) async -> MediaSendResult) async -> AttachmentBatchResult {
        guard !Task.isCancelled, permits(), attachmentBatchProgress == nil, recipient == confirmed,
              account == boundAccount, canMessageIdentity(recipient), !items.isEmpty, claim() else { return .notStarted }
        let total = items.count
        attachmentBatchProgress = .init(kind: kind, recipient: recipient, total: total)
        defer { attachmentBatchProgress = nil }
        var completed = 0
        for item in items {
            guard !Task.isCancelled, permits(), canMessageIdentity(recipient) else {
                return .stopped(confirmed: completed, total: total, reason: .interrupted)
            }
            switch await send(item) {
            case .recorded(.accepted), .recorded(.simulated):
                completed += 1
                attachmentBatchProgress?.confirmed = completed
            case .recorded(.rejected):
                return .stopped(confirmed: completed, total: total, reason: .rejected)
            case .recorded(.notSubmitted), .notStarted:
                return .stopped(confirmed: completed, total: total, reason: .notSubmitted)
            default:
                return .stopped(confirmed: completed, total: total, reason: .needsReview)
            }
        }
        return .complete(total)
    }

    func ownsPendingPicture(_ intent: PictureSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return source == nil && intent.delivery.account == boundAccount &&
            intent.delivery.recipient == intent.confirmedRecipient && intent.delivery.phase == .submitting &&
            canMessageIdentity(intent.confirmedRecipient) && activeText.contains(key) &&
            (intent.delivery.manualPictureFingerprint.map { $0 == intent.picture.retryFingerprint } ?? true) &&
            snapshot.messages.contains {
                $0.key == key && $0.delivery == intent.delivery && $0.localPicture == true &&
                    $0.originalPhotoSource == intent.picture.originalSource
            }
    }

    @MainActor
    @discardableResult
    func sendFile(_ file: OutgoingFile, to recipient: String, confirmedRecipient: String,
                  using driver: any FileSubmissionDriver, now: Date = Date()) async -> Bool {
        await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                        media: .file(file.summary, manualDigest: file.sha256), now: now, preview: .file(.ordinary(file))) { delivery in
            await driver.submitFile(.init(delivery: delivery, file: file, confirmedRecipient: confirmedRecipient))
        }
    }

    @MainActor
    func sendPrivateFile(_ file: OutgoingFile, to peer: String, using driver: NativeWorkspace,
                         permitted: () -> Bool) async -> Bool {
        guard permitted(), isCachedOrdinaryContact(peer), PrivateMessageCodec.id(for: file.name) != nil else { return false }
        let outcome = await performMediaSend(to: peer, confirmed: peer, account: driver.account,
            media: .file(file.summary, manualDigest: file.sha256), now: .now, privateMessage: true) { delivery in
            await driver.submitPrivateFile(.init(delivery: delivery, file: file, confirmedRecipient: peer), permitted: permitted)
        }
        if case .recorded(.accepted) = outcome { return true }
        return false
    }

    @MainActor
    @discardableResult
    func sendDiskFile(_ file: DiskOutgoingFile, to recipient: String, confirmedRecipient: String,
                      using driver: any DiskFileSubmissionDriver, now: Date = Date()) async -> Bool {
        guard source == nil, file.staging.ready, file.summary.isValid, file.summary.sourceSHA256 != nil else { return false }
        return await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                               media: .file(file.summary), now: now, preview: .file(.disk(file))) { delivery in
            await driver.submitDiskFile(.init(delivery: delivery, file: file, confirmedRecipient: confirmedRecipient))
        }
    }

    func ownsPendingDiskFile(_ intent: DiskFileSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return source == nil && intent.delivery.account == boundAccount &&
            intent.delivery.recipient == intent.confirmedRecipient && intent.delivery.phase == .submitting &&
            canMessageIdentity(intent.confirmedRecipient) && activeText.contains(key) &&
            snapshot.messages.contains { $0.key == key && $0.delivery == intent.delivery && $0.attachedFile == intent.file.summary }
    }

    @MainActor
    @discardableResult
    func sendVideo(_ video: OutgoingVideo, to recipient: String, confirmedRecipient: String,
                   using driver: any VideoSubmissionDriver, now: Date = Date()) async -> Bool {
        guard video.summary.isValid, video.original == nil || (source == nil && video.original?.staging.ready == true)
        else { return false }
        return await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                        media: .video(video.summary, fingerprint: video.retryFingerprint), now: now, preview: .video(video)) { delivery in
            await driver.submitVideo(.init(delivery: delivery, video: video, confirmedRecipient: confirmedRecipient))
        }
    }

    @MainActor
    func sendVideoBatch(_ batch: ReviewedVideoBatch, to recipient: String, confirmedRecipient: String,
                        using driver: any VideoSubmissionDriver, permits: () -> Bool) async -> AttachmentBatchResult {
        await sendStagedAttachments(batch.videos.map(StagedConversationAttachment.video), kind: .video,
                                    to: recipient, confirmed: confirmedRecipient, account: driver.account,
                                    video: driver, permits: permits)
    }

    func ownsPendingVideo(_ intent: VideoSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return source == nil && intent.delivery.account == boundAccount &&
            intent.delivery.recipient == intent.confirmedRecipient && intent.delivery.phase == .submitting &&
            canMessageIdentity(intent.confirmedRecipient) && activeText.contains(key) &&
            (intent.delivery.manualVideoFingerprint.map { $0 == intent.video.retryFingerprint } ?? true) &&
            snapshot.messages.contains { $0.key == key && $0.delivery == intent.delivery && $0.attachedVideo == intent.video.summary }
    }

    @MainActor
    @discardableResult
    func sendVoice(_ note: OutgoingVoice, to recipient: String, confirmedRecipient: String,
                   using driver: any VoiceSubmissionDriver, now: Date = Date()) async -> Bool {
        await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                        media: .voice(note.durationMS), now: now, preview: .voice(note)) { delivery in
            await driver.submitVoice(.init(delivery: delivery, voice: note, confirmedRecipient: confirmedRecipient))
        }
    }

    func ownsPendingVoice(_ intent: VoiceSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return source == nil && intent.delivery.account == boundAccount &&
            intent.delivery.recipient == intent.confirmedRecipient && intent.delivery.phase == .submitting &&
            canMessageIdentity(intent.confirmedRecipient) && activeText.contains(key) &&
            (intent.delivery.manualVoicePart.map { MCPFileIdentity.digest(intent.voice.pcm) == $0.noteDigest } ?? true) &&
            snapshot.messages.contains {
                $0.key == key && $0.delivery == intent.delivery &&
                    $0.attachedVoice == .init(durationMS: intent.voice.durationMS,
                                             protectedPacket: nil, localPart: intent.part)
            }
    }

    func failedVoiceRetry(_ key: MessageKey) -> FailedVoiceRetry? {
        guard hasOpenLiveInbox, voiceSendProgress == nil, canReadLocalThread(key.threadID),
              let first = storedRow(key),
              let firstDelivery = first.delivery, firstDelivery.retryOperation == nil,
              let group = firstDelivery.failedManualVoicePart(first) else { return nil }
        let rows = snapshot.messages.filter {
            $0.delivery?.manualVoicePart?.batch == group.batch && $0.delivery?.retryOperation == nil
        }
        guard rows.count == group.total else { return nil }
        var parts: [FailedVoiceRetry.Entry] = []
        for row in rows {
            guard row.threadID == key.threadID, !isRecalled(row.serviceKey), let delivery = row.delivery,
                  let part = delivery.manualVoicePart, part.total == group.total, part.recordingDigest == group.recordingDigest,
                  let duration = row.attachedVoice?.durationMS, delivery.validates(message: row, in: boundAccount)
            else { return nil }
            parts.append(.init(key: row.key, delivery: delivery, part: part, duration: duration))
        }
        parts.sort { $0.part.index < $1.part.index }
        guard parts.map(\.part.index) == Array(1...group.total) else { return nil }
        let confirmed = parts.prefix { $0.delivery.phase == .accepted }.count
        guard confirmed < parts.count, parts[confirmed].key == key,
              parts.dropFirst(confirmed).allSatisfy({ [.notSubmitted, .rejected].contains($0.delivery.phase) })
        else { return nil }
        return .init(batch: group.batch, recipient: key.threadID, account: boundAccount, parts: parts, confirmed: confirmed)
    }

    func voiceAudioForRetry(_ review: FailedVoiceRetry) -> VoiceRetryAudio? {
        guard let cached = voiceRetryMemory else { return nil }
        guard cached.deadline > .now else { voiceRetryMemory = nil; return nil }
        return cached.batch == review.batch && review.matches(cached.audio) ? cached.audio : nil
    }

    func clearVoiceRetryAudio() {
        voiceRetryExpiry?.cancel()
        voiceRetryExpiry = nil
        voiceRetryEpoch = UUID()
        voiceRetryMemory = nil
    }

    @MainActor
    func resumeVoiceRecording(_ review: FailedVoiceRetry, audio: VoiceRetryAudio, confirmedRecipient: String,
                              permitted: () -> Bool, using driver: any VoiceSubmissionDriver,
                              now: Date = .now) async -> VoiceRecordingResult {
        let time = now.timeIntervalSince1970.rounded(.down)
        guard let head = review.parts.dropFirst(review.confirmed).first,
              !Task.isCancelled, permitted(), confirmedRecipient == review.recipient, driver.account == boundAccount,
              failedVoiceRetry(head.key) == review, review.matches(audio), canReserveSendSlots(review.remaining),
              time.isFinite, (1...Double(UInt32.max)).contains(time) else { return .notStarted }
        let pending = review.parts.dropFirst(review.confirmed)
        var existing = Set(snapshot.messages.compactMap(\.delivery?.clientID))
        var rows: [ChatMessage] = []
        var links: [(Int, String)] = []
        for part in pending {
            let operation = UUID().uuidString.lowercased()
            let client = TextDelivery.protocolID(for: operation)
            guard client != 0, existing.insert(client).inserted,
                  let index = snapshot.messages.firstIndex(where: { $0.key == part.key && $0.delivery == part.delivery })
            else { return .notStarted }
            let delivery = TextDelivery(operation: operation, clientID: client, createdAt: UInt32(time),
                                        account: boundAccount, recipient: confirmedRecipient,
                                        phase: .notSubmitted, manualVoicePart: part.part)
            links.append((index, operation))
            rows.append(.init(id: "local-" + operation, threadID: confirmedRecipient, body: "语音", outgoing: true,
                              timestamp: time, delivery: delivery,
                              attachedVoice: .init(durationMS: part.duration, protectedPacket: nil, localPart: part.part.displayedPart)))
        }
        guard edit({ state in
            for (index, operation) in links { state.messages[index].delivery?.retryOperation = operation }
            state.messages.append(contentsOf: rows)
        }) else { return .notStarted }
        let epoch = voiceRetryEpoch
        let result = await dispatchVoiceRows(rows, notes: Array(audio.notes.dropFirst(review.confirmed)), to: confirmedRecipient,
            confirmed: review.confirmed, total: review.parts.count, permitted: permitted, using: driver, reviewed: false)
        rememberRetryAudio(audio, batch: review.batch, epoch: epoch, after: result)
        return result
    }

    @MainActor
    private func rememberRetryAudio(_ audio: VoiceRetryAudio, batch: UUID, epoch: UUID, after result: VoiceRecordingResult) {
        guard voiceRetryEpoch == epoch else { return }
        if case .stopped(_, _, false) = result, !Task.isCancelled, hasOpenLiveInbox {
            voiceRetryExpiry?.cancel()
            let deadline = ContinuousClock.now.advanced(by: .seconds(180))
            voiceRetryMemory = (batch, deadline, audio)
            voiceRetryExpiry = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, self.voiceRetryMemory?.deadline == deadline else { return }
                self.voiceRetryMemory = nil
                self.voiceRetryExpiry = nil
            }
        } else if voiceRetryMemory?.batch == batch {
            clearVoiceRetryAudio()
        }
    }

    struct MCPVoiceReport {
        let confirmed: Int
        let total: Int
        let uncertain: Bool
        let rejected: Bool
    }

    /// Reserve the whole reviewed plan before the first network operation.
    /// Only the live call that created these rows can mark an untouched part
    /// as submitting. Stops and restarts never replay a voice recording.
    @MainActor
    func sendVoiceRecording(_ recording: VoiceRecording, to recipient: String, confirmedRecipient: String,
                            using driver: any VoiceSubmissionDriver, now: Date = Date()) async -> VoiceRecordingResult {
        await performVoiceRecording(recording, to: recipient, confirmedRecipient: confirmedRecipient,
                                    using: driver, now: now, permitted: { true }, reviewed: nil)
    }

    @MainActor
    private func performVoiceRecording(_ recording: VoiceRecording, to recipient: String, confirmedRecipient: String,
                                       using driver: any VoiceSubmissionDriver, now: Date, permitted: () -> Bool,
                                       reviewed: (batch: UUID, fingerprint: String)?) async -> VoiceRecordingResult {
        let time = now.timeIntervalSince1970.rounded(.down)
        guard !Task.isCancelled, permitted(), voiceSendProgress == nil, recipient == confirmedRecipient,
              canMessageIdentity(recipient), driver.account == snapshot.account,
              time.isFinite, (1...Double(UInt32.max)).contains(time),
              let notes = try? recording.notes(), (1...VoiceRecording.maxParts).contains(notes.count),
              canReserveSendSlots(notes.count)
        else { return .notStarted }

        let sequence = reviewed?.batch ?? UUID()
        let recoveryAudio = reviewed == nil && hasOpenLiveInbox ? VoiceRetryAudio(recording, notes: notes) : nil
        var existing = Set(snapshot.messages.compactMap(\.delivery?.clientID))
        var rows: [ChatMessage] = []
        let total = notes.count
        for (index, note) in notes.enumerated() {
            let operation = (index == 0 ? reviewed?.batch ?? UUID() : UUID()).uuidString.lowercased()
            let client = TextDelivery.protocolID(for: operation)
            guard client != 0, existing.insert(client).inserted else { return .notStarted }
            var delivery = TextDelivery(operation: operation, clientID: client, createdAt: UInt32(time),
                                        account: snapshot.account, recipient: recipient, phase: .notSubmitted)
            if let reviewed {
                delivery.mcpVoicePart = .init(batch: sequence, fingerprint: reviewed.fingerprint, index: index + 1, total: total)
            } else if let recoveryAudio {
                delivery.manualVoicePart = .init(batch: sequence, recordingDigest: recoveryAudio.recordingDigest,
                    noteDigest: recoveryAudio.noteDigests[index], index: index + 1, total: total)
            }
            let part = total > 1 ? VoicePart(sequence: sequence, index: index + 1, count: total) : nil
            rows.append(.init(id: "local-" + operation, threadID: recipient, body: "语音", outgoing: true,
                              timestamp: time, delivery: delivery,
                              attachedVoice: .init(durationMS: note.durationMS, protectedPacket: nil, localPart: part)))
        }
        guard edit({ $0.messages.append(contentsOf: rows) }) else { return .notStarted }
        let epoch = voiceRetryEpoch
        let result = await dispatchVoiceRows(rows, notes: notes, to: recipient, confirmed: 0, total: total,
                                              permitted: permitted, using: driver, reviewed: reviewed != nil)
        if let recoveryAudio { rememberRetryAudio(recoveryAudio, batch: sequence, epoch: epoch, after: result) }
        return result
    }

    @MainActor
    private func dispatchVoiceRows(_ rows: [ChatMessage], notes: [OutgoingVoice], to recipient: String, confirmed prior: Int,
                                   total: Int, permitted: () -> Bool, using driver: any VoiceSubmissionDriver,
                                   reviewed: Bool) async -> VoiceRecordingResult {
        var confirmed = prior
        reservedVoiceKeys = Set(rows.map(\.key))
        voiceSendProgress = .init(recipient: recipient, confirmed: prior, total: total)
        defer { reservedVoiceKeys.removeAll(); voiceSendProgress = nil }
        for (row, note) in zip(rows, notes) {
            let key = row.key
            guard !Task.isCancelled, permitted(), driver.account == snapshot.account, canMessageIdentity(recipient),
                  let index = snapshot.messages.firstIndex(where: { $0 == row }),
                  var delivery = row.delivery else {
                return .stopped(confirmed: confirmed, total: total, uncertain: false)
            }
            delivery.phase = .submitting
            guard edit({ $0.messages[index].delivery = delivery }) else {
                return .stopped(confirmed: confirmed, total: total, uncertain: false)
            }
            activeText.insert(key)
            var result = await driver.submitVoice(.init(delivery: delivery, voice: note,
                                                       confirmedRecipient: recipient, part: row.attachedVoice?.localPart))
            activeText.remove(key)
            if reviewed, case .simulated = result { result = .needsReview }
            if case .accepted(let id) = result,
               !TextDelivery.validServerID(id) || snapshot.messages.contains(where: {
                   $0.key != key && $0.threadID == recipient && $0.delivery?.serverID == id
               }) {
                result = .needsReview
            }
            guard let index = snapshot.messages.firstIndex(where: { $0.key == key && $0.delivery == delivery }),
                  edit({ state in
                      state.messages[index].delivery?.finish(result)
                  }) else { return .stopped(confirmed: confirmed, total: total, uncertain: true) }
            if case .accepted = result { await retainSentMedia(.voice(note), for: key) }
            switch result {
            case .accepted, .simulated:
                confirmed += 1
                voiceSendProgress?.confirmed = confirmed
            default:
                return .stopped(confirmed: confirmed, total: total, uncertain: result == .needsReview)
            }
        }
        return .complete(total)
    }

    @MainActor
    @discardableResult
    func sendSticker(_ sticker: OutgoingSticker, to recipient: String, confirmedRecipient: String,
                     using driver: any StickerSubmissionDriver, now: Date = Date()) async -> Bool {
        await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                        media: .sticker(sticker.id), now: now, preview: .sticker(sticker)) { delivery in
            await driver.submitSticker(.init(delivery: delivery, sticker: sticker, confirmedRecipient: confirmedRecipient))
        }
    }

    @MainActor
    func sendLink(_ card: LinkCard, to recipient: String, confirmedRecipient: String,
                  using driver: any LinkSubmissionDriver, now: Date = Date()) async -> Bool {
        guard card.canSend else { return false }
        return await sendMedia(to: recipient, confirmed: confirmedRecipient, account: driver.account,
                               media: .link(card), now: now) { delivery in
            await driver.submitLink(.init(delivery: delivery, card: card, confirmedRecipient: confirmedRecipient))
        }
    }

    @MainActor
    func ownsPendingLink(_ intent: LinkSubmission) -> Bool {
        let key = MessageKey(threadID: intent.confirmedRecipient, serverOrLocalID: "local-" + intent.delivery.operation)
        return intent.delivery.account == boundAccount && intent.delivery.recipient == intent.confirmedRecipient &&
            intent.delivery.phase == .submitting && activeText.contains(key) &&
            snapshot.messages.contains { $0.key == key && $0.delivery == intent.delivery && $0.attachedLink == intent.card }
    }

    private enum LocalMedia {
        case picture(OriginalPhotoSource?, fingerprint: String? = nil), file(AttachedFile, manualDigest: String? = nil)
        case video(AttachedVideo, fingerprint: String? = nil), voice(UInt32), sticker(String), link(LinkCard)
    }

    private enum MediaSendResult {
        case notStarted, recorded(DeliveryPhase), receiptNotSaved
    }

    private enum ManualMediaRetry {
        case file(FailedFileRetry), picture(FailedPictureRetry), video(FailedVideoRetry)

        var key: MessageKey {
            switch self {
            case .file(let review): review.key
            case .picture(let review): review.key
            case .video(let review): review.key
            }
        }
    }

    private enum ReviewedMediaSend {
        case link(String, String), sticker(String, String), file(String, String), picture(String, String), video(String, String)

        var operation: String {
            switch self {
            case .link(let operation, _), .sticker(let operation, _), .file(let operation, _),
                 .picture(let operation, _), .video(let operation, _): operation
            }
        }
    }

    @MainActor
    private func sendMedia(to recipient: String, confirmed: String, account: String,
                           media: LocalMedia, now: Date, preview: SentMediaSource? = nil,
                           submit: (TextDelivery) async -> TextSubmissionOutcome) async -> Bool {
        if case .recorded = await performMediaSend(to: recipient, confirmed: confirmed, account: account,
                                                  media: media, now: now, preview: preview, submit: submit) { return true }
        return false
    }

    @MainActor
    private func performMediaSend(to recipient: String, confirmed: String, account: String,
                                  media: LocalMedia, now: Date,
                                  reviewed: ReviewedMediaSend? = nil,
                                  retrying: ManualMediaRetry? = nil, preview: SentMediaSource? = nil,
                                  privateMessage: Bool = false,
                                  imageGroupID: String? = nil,
                                  imageGroupCount: Int? = nil,
                                  forward: (ForwardBatchStamp,String)? = nil,
                                  submit: (TextDelivery) async -> TextSubmissionOutcome) async -> MediaSendResult {
        let time = now.timeIntervalSince1970.rounded(.down)
        guard source != nil || PrivateThread(account: boundAccount, peer: recipient).enabled == privateMessage else { return .notStarted }
        guard !Task.isCancelled, recipient == confirmed, canMessageIdentity(recipient),
              account == snapshot.account, time.isFinite, (1...Double(UInt32.max)).contains(time),
              canReserveSendSlots() else { return .notStarted }
        let retryIndex: Int?
        if let retrying {
            guard reviewed == nil, recipient == retrying.key.threadID,
                  let index = snapshot.messages.firstIndex(where: { $0.key == retrying.key })
            else { return .notStarted }
            switch (retrying, media) {
            case (.file(let review), .file(let file, let digest)):
                guard failedFileRetry(review.key) == review, file == review.file, digest == review.sha256
                else { return .notStarted }
            case (.picture(let review), .picture(let original, let digest)):
                guard failedPictureRetry(review.key) == review, original == review.originalSource, digest == review.fingerprint
                else { return .notStarted }
            case (.video(let review), .video(let video, let digest)):
                guard failedVideoRetry(review.key) == review, video == review.video, digest == review.fingerprint
                else { return .notStarted }
            default: return .notStarted
            }
            retryIndex = index
        } else { retryIndex = nil }
        let operation = reviewed?.operation ?? UUID().uuidString.lowercased()
        let clientID = TextDelivery.protocolID(for: operation)
        guard clientID != 0, !snapshot.messages.contains(where: { $0.delivery?.clientID == clientID || $0.delivery?.operation == operation })
        else { return .notStarted }
        var record = TextDelivery(operation: operation, clientID: clientID, createdAt: UInt32(time),
                                  account: snapshot.account, recipient: recipient, phase: .submitting)
        if let (stamp, digest) = forward {
            guard stamp.valid, stamp.media != nil, reviewed == nil, retrying == nil, !privateMessage, !snapshot.messages.contains(where: {
                $0.delivery?.manualForwardFingerprint == digest && ($0.delivery?.phase == .submitting || $0.delivery?.phase == .needsReview)
            }) else { return .notStarted }
            record.forwardBatch = stamp; record.manualForwardFingerprint = digest
        }
        if case .link(_, let digest) = reviewed { record.mcpShareFingerprint = digest }
        if case .sticker(_, let digest) = reviewed { record.mcpStickerDigest = digest }
        if case .file(_, let fingerprint) = reviewed { record.mcpFileFingerprint = fingerprint }
        if case .picture(_, let fingerprint) = reviewed { record.mcpPictureFingerprint = fingerprint }
        if case .video(_, let fingerprint) = reviewed { record.mcpVideoFingerprint = fingerprint }
        let id = "local-" + operation
        let row: ChatMessage
        switch media {
        case .picture(let original, let fingerprint):
            if source == nil, reviewed == nil { record.manualPictureFingerprint = fingerprint }
            row = .init(id: id, threadID: recipient, body: "图片", outgoing: true,
                        timestamp: time, delivery: record, localPicture: true, originalPhotoSource: original,
                        imageGroupID: imageGroupID, imageGroupCount: imageGroupCount)
        case .file(let summary, let manualDigest):
            if source == nil, reviewed == nil, summary.sourceSHA256 == nil { record.manualFileSHA256 = manualDigest }
            row = .init(id: id, threadID: recipient, body: "文件", outgoing: true,
                        timestamp: time, delivery: record, attachedFile: summary)
        case .video(let summary, let fingerprint):
            if source == nil, reviewed == nil { record.manualVideoFingerprint = fingerprint }
            row = .init(id: id, threadID: recipient, body: "视频", outgoing: true,
                        timestamp: time, delivery: record,
                        attachedVideo: summary,
                        imageGroupID: imageGroupID, imageGroupCount: imageGroupCount)
        case .voice(let duration):
            row = .init(id: id, threadID: recipient, body: "语音", outgoing: true,
                        timestamp: time, delivery: record, attachedVoice: .init(durationMS: duration, protectedPacket: nil))
        case .sticker(let digest):
            row = .init(id: id, threadID: recipient, body: "表情", outgoing: true,
                        timestamp: time, delivery: record, attachedSticker: .init(digest: digest, protectedPacket: nil))
        case .link(let card):
            row = .init(id: id, threadID: recipient, body: "链接卡片", outgoing: true,
                        timestamp: time, delivery: record, attachedLink: card)
        }
        guard forward == nil || record.validates(message: row, in: boundAccount) else { return .notStarted }
        guard edit({ state in
            if let retryIndex { state.messages[retryIndex].delivery?.retryOperation = record.operation }
            state.messages.append(row)
            state.deletedConversations?.remove(recipient)
        }) else { return .notStarted }
        let key = row.key
        activeText.insert(key)
        defer { activeText.remove(key) }
        var outcome = await submit(record)
        if forward != nil, case .completedFileUpload = outcome { outcome = .notSubmitted }
        if reviewed != nil || forward != nil, case .simulated = outcome { outcome = .needsReview }
        if case .accepted(let serverID) = outcome,
           snapshot.messages.contains(where: { $0.key != key && $0.threadID == recipient &&
               $0.delivery?.serverID == serverID }) {
            outcome = .needsReview
        }
        guard let index = snapshot.messages.firstIndex(where: { $0.key == key && $0.delivery == record }) else {
            return .receiptNotSaved
        }
        var settled = record
        settled.finish(outcome)
        let saved = edit { state in
            state.messages[index].delivery = settled
        }
        if saved, settled.phase == .accepted { await retainSentMedia(preview, for: key) }
        return saved ? .recorded(settled.phase) : .receiptNotSaved
    }

    func reset() {
        edit { state in
            state.messages.removeAll { $0.isLocal && ($0.delivery == nil || $0.delivery?.phase == .simulated) }
        }
    }
}
