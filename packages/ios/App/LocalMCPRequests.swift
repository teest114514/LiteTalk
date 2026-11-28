import CryptoKit
import Foundation
import Observation

struct LocalMCPVoiceAction: Equatable {
    enum Intent: Equatable {
        case dial
        case answer(ForegroundCallNotices.Notice)
        case decline(ForegroundCallNotices.Notice)
        case start([String])
        case join(invitation: String)
        case invite(call: String, members: [String])
        case hangup(call: String)
    }

    let thread: String
    let intent: Intent

    var name: String {
        switch intent {
        case .dial: "dial"
        case .answer: "answer"
        case .decline: "decline"
        case .start: "conference_start"
        case .join: "conference_join"
        case .invite: "invite"
        case .hangup: "hangup"
        }
    }

    var needsMicrophone: Bool {
        switch intent {
        case .dial, .start, .join, .answer: true
        case .invite, .hangup, .decline: false
        }
    }

    var incoming: ForegroundCallNotices.Notice? {
        switch intent {
        case .answer(let notice), .decline(let notice): notice
        default: nil
        }
    }

    func permitsIncoming(_ current: ForegroundCallNotices.Notice?, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let notice = incoming, current == notice, notice.caller == thread, !notice.video, notice.deadline > now
        else { return false }
        switch intent {
        case .answer: return notice.canAnswer
        case .decline: return notice.canDecline
        default: return false
        }
    }
}

struct LocalMCPVoiceState {
    var call: String?
    var phase: VoiceCallReceipt.Phase?
    var invitation: String?
    var incoming: ForegroundCallNotices.Notice?
    var canInvite = false
}

enum LocalMCPVoiceHandoff {
    case handedOff, notSubmitted, declined(CallDeclineOutcome)
}

struct LocalMCPSavedEdit: Equatable {
    let edit: StickerLibraryEdit
    let operation: String
    var original: MessageKey?
    var expected: [String]?
    var preparation: String?

    var action: String {
        switch edit {
        case .save: "add"
        case .move: "move"
        case .remove: "remove"
        default: "unsupported"
        }
    }
}

enum LocalMCPStickerMedia: Equatable {
    case prepare
    case saved(token: String, digest: String)
}

struct LocalMCPStickerSend: Equatable {
    let recipient: String
    let token: String
    let digest: String
    let operation: String
}

enum LocalMCPUploadMedia: String {
    case file, image, video, voice
    var sendAction: String { "send_" + rawValue }
    var toolName: String { "wechat_" + sendAction }
}

enum LocalMCPUploadKind: Equatable {
    case file, image(MCPPictureQuality), video(VideoKind), voice

    var media: LocalMCPUploadMedia {
        switch self {
        case .file: .file
        case .image: .image
        case .video: .video
        case .voice: .voice
        }
    }
    var sendAction: String { media.sendAction }
}

struct LocalMCPFileSend: Equatable {
    let uploadID: UUID
    let recipient: String
    let identity: MCPFileIdentity
    let operation: String
    var kind: LocalMCPUploadKind = .file
}

/// One temporary upload for the foreground grant. Uploading alone does
/// not open a path, decode an image or dispatch a WeChat operation.
@MainActor
@Observable
final class LocalMCPFileUploads {
    static let chunkBytes = 10 * 1024
    private static let grantBytes = 8 * 1024 * 1024
    private let permitted: () -> Bool
    private var revoked = false
    private var bytes = Data()
    private var spent = 0
    private var verified = false
    private(set) var selection: LocalMCPFileSend?
    private(set) var request: UUID?

    init(permitted: @escaping () -> Bool) { self.permitted = permitted }
    var isAuthorized: Bool { !revoked && permitted() }
    var received: Int { bytes.count }

    func begin(recipient: String, identity: MCPFileIdentity, operation: String, kind: LocalMCPUploadKind = .file) -> LocalMCPFileSend? {
        guard isAuthorized else { return nil }
        if let selection {
            return (selection.recipient == recipient && selection.identity == identity &&
                    selection.operation == operation && selection.kind == kind) ? selection : nil
        }
        guard identity.count <= Self.grantBytes - spent else { return nil }
        let new = LocalMCPFileSend(uploadID: UUID(), recipient: recipient, identity: identity, operation: operation, kind: kind)
        selection = new
        return new
    }

    func append(_ chunk: Data, at offset: Int, to id: UUID) -> Bool {
        guard isAuthorized, let selection, selection.uploadID == id, !verified, request == nil,
              (1...Self.chunkBytes).contains(chunk.count), (0...bytes.count).contains(offset),
              chunk.count <= selection.identity.count - offset else { return false }
        if offset < bytes.count {
            let end = offset + chunk.count
            return end <= bytes.count && bytes[offset..<end].elementsEqual(chunk)
        }
        guard chunk.count <= Self.grantBytes - spent else { return false }
        bytes.append(chunk)
        spent += chunk.count
        return true
    }

    func verify(_ selection: LocalMCPFileSend) -> Bool {
        guard isAuthorized, self.selection == selection, bytes.count == selection.identity.count else { return false }
        if verified { return true }
        guard MCPFileIdentity.digest(bytes) == selection.identity.sha256 else { clear(); return false }
        verified = true
        return true
    }

    func bind(_ id: UUID, to selection: LocalMCPFileSend) -> Bool {
        guard isAuthorized, self.selection == selection, verified, request == nil || request == id else { return false }
        request = id
        return true
    }

    func permitsSend(_ selection: LocalMCPFileSend, request id: UUID) -> Bool {
        isAuthorized && verified && self.selection == selection && request == id
    }

    func file(_ selection: LocalMCPFileSend, request id: UUID) -> OutgoingFile? {
        guard permitsSend(selection, request: id) else { return nil }
        return try? OutgoingFile(name: selection.identity.name, bytes: bytes)
    }

    func discard(_ id: UUID) -> Bool {
        guard isAuthorized, selection?.uploadID == id, request == nil else { return false }
        clear()
        return true
    }

    func releaseInactiveReview(_ current: UUID?) {
        if let request, request != current { clear() }
    }

    func revoke() {
        revoked = true
        clear()
    }

    private func clear() { selection = nil; request = nil; verified = false; bytes = Data() }
}

enum LocalMCPContactSetting: Equatable {
    enum Field: String {
        case chatsOnly = "chats_only", hideMyPosts = "hide_my_posts", hideTheirPosts = "hide_their_posts"

        var title: String {
            switch self {
            case .chatsOnly: "仅聊天"
            case .hideMyPosts: "不让对方看我的朋友圈"
            case .hideTheirPosts: "不看对方的朋友圈"
            }
        }

        func isOn(_ settings: FriendPrivacy) -> Bool {
            switch self {
            case .chatsOnly: settings.chatsOnly
            case .hideMyPosts: settings.hideMyPosts
            case .hideTheirPosts: settings.hideTheirPosts
            }
        }

        func desired(_ value: Bool, from baseline: FriendPrivacy) -> FriendPrivacy? {
            // Match the phone panel: existing Moments restrictions are
            // preserved while Chats Only is on.
            guard self == .chatsOnly || !baseline.chatsOnly else { return nil }
            var desired = baseline
            switch self {
            case .chatsOnly: desired.chatsOnly = value
            case .hideMyPosts: desired.hideMyPosts = value
            case .hideTheirPosts: desired.hideTheirPosts = value
            }
            return desired != baseline ? desired : nil
        }
    }

    enum Baseline: Equatable {
        case remark(ContactRemarkSnapshot), privacy(ContactPrivacySnapshot)
    }

    case remark(String)
    case privacy(Field, Bool)

    var action: String {
        switch self { case .remark: "remark"; case .privacy: "privacy" }
    }

    var title: String {
        switch self {
        case .remark(let value): value.isEmpty ? "清除联系人备注" : "更改联系人备注"
        case .privacy(let field, _): field.title
        }
    }

    func accepts(_ baseline: Baseline, peer: String) -> Bool {
        switch (self, baseline) {
        case (.remark(let desired), .remark(let current)):
            current.isValid && current.profile.id == peer &&
                ContactRemarkSnapshot.validRemark(desired) && current.remark != desired
        case (.privacy(let field, let value), .privacy(let current)):
            current.isValid && current.peer == peer && field.desired(value, from: current.settings) != nil
        default: false
        }
    }
}

struct LocalMCPAttachmentSelection: Equatable {
    enum Scope: String { case selected, archive }
    let messageID: String
    let key: MessageKey
    let variant: LocalMediaStatus.Variant
    let fingerprint: SHA256.Digest
    let byteCount: UInt64?
    let quoteTarget: MessageKey?
    let scope: Scope
    var isQuoted: Bool { quoteTarget != nil }

    init?(messageID: String, row: ChatMessage, variant: LocalMediaStatus.Variant, originalAvailable: Bool,
          quoted: Bool = false, scope: Scope = .selected) {
        guard UUID(uuidString: messageID) != nil, !quoted || row.quoteKey != nil,
              let packet = Self.packet(row, variant, quoted: quoted),
              variant != .originalImage || originalAvailable else { return nil }
        if let bytes = Self.knownLength(row, variant), bytes > UInt64(LocalMCPDownloadAsset.maximumBytes) { return nil }
        self.messageID = messageID
        key = row.key
        self.variant = variant
        fingerprint = SHA256.hash(data: packet)
        byteCount = quoted ? nil : Self.knownLength(row, variant)
        quoteTarget = quoted ? row.quoteKey : nil
        self.scope = scope
    }

    func matches(_ row: ChatMessage) -> Bool {
        guard row.key == key, !isQuoted || row.quoteKey == quoteTarget,
              (isQuoted ? nil : Self.knownLength(row, variant)) == byteCount,
              let packet = Self.packet(row, variant, quoted: isQuoted) else { return false }
        return SHA256.hash(data: packet) == fingerprint
    }

    func isCurrent(_ row: ChatMessage, in store: DemoStore) -> Bool {
        matches(row) && (!isQuoted || store.quotedMedia(for: key)?.mediaVariants.contains(variant) == true)
    }

    var title: String {
        switch variant {
        case .file: "文件"
        case .originalImage: "原图文件"
        case .standardImage: "清晰版图片预览"
        case .thumbnail: "缩略图"
        case .originalPreview: "原图预览"
        case .standardVideo: "标准视频"
        case .originalVideo: "原始视频"
        case .voice: "语音（解码 WAV）"
        case .voiceEncoded: "语音原件（SILK）"
        case .sticker: "表情原件"
        case .stickerThumbnail: "表情缩略图"
        case .channels: "视频号视频"
        case .channelsCover: "视频号封面"
        }
    }

    private static func knownLength(_ row: ChatMessage, _ variant: LocalMediaStatus.Variant) -> UInt64? {
        switch variant {
        case .file: row.attachedFile?.byteCount
        case .standardVideo, .originalVideo:
            row.attachedVideo?.copies.first(where: { $0.kind == (variant == .standardVideo ? .standard : .original) })?.byteCount
        default: nil
        }
    }

    private static func packet(_ row: ChatMessage, _ variant: LocalMediaStatus.Variant, quoted: Bool) -> Data? {
        guard !row.isLocal, TextDelivery.validServerID(row.id) else { return nil }
        if quoted {
            guard let excerpt = row.embeddedQuote, excerpt.isValid, excerpt.mediaVariants.contains(variant) else { return nil }
            return excerpt.image?.protectedPacket ?? excerpt.sticker?.protectedPacket
        }
        if variant == .channelsCover, let card = row.attachedLink, card.kind == .channels, card.isValid {
            return card.coverEvidence
        }
        guard let (kind, packet) = LocalArchiveReader.PreviewKind.incoming(row) else { return nil }
        switch (kind, variant) {
        case (.file, .file), (.image, .originalImage), (.voice, .voice), (.voice, .voiceEncoded),
             (.sticker, .sticker), (.channels, .channels):
            return packet
        case (.image, .standardImage), (.image, .thumbnail), (.image, .originalPreview):
            guard case .preview(let copy) = variant.cacheSlot, row.attachedImage?.variants.contains(copy) == true
            else { return nil }
            return packet
        case (.video, .standardVideo), (.video, .originalVideo):
            guard case .movie(let copy) = variant.cacheSlot, row.attachedVideo?.copies.contains(where: { $0.kind == copy }) == true
            else { return nil }
            return packet
        default: return nil
        }
    }
}

struct LocalMCPDownloadAsset: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    static let chunkSize = 256 * 1024
    let bytes: Data
    let name: String
    let mime: String
    let sha256: String

    init(bytes: Data, name: String, mime: String) throws {
        try Task.checkCancellation()
        guard (1...Self.maximumBytes).contains(bytes.count), AttachedFile.validName(name),
              ["application/octet-stream", "image/jpeg", "image/png", "image/gif", "image/webp",
               "image/x-wxgf", "video/mp4", "video/quicktime", "audio/wav", "audio/silk"].contains(mime)
        else { throw FileChoiceError.tooLarge }
        self.bytes = bytes
        self.name = name
        self.mime = mime
        sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
final class LocalMCPAttachmentDownloads {
    struct Item {
        let selection: LocalMCPAttachmentSelection
        let asset: LocalMCPDownloadAsset
    }
    private let permitted: () -> Bool
    private var revoked = false
    private var items: [UUID: Item] = [:]
    private(set) var delivered = 0
    var isAuthorized: Bool { !revoked && permitted() }
    var hasCapacity: Bool { items.count < 2 }

    init(permitted: @escaping () -> Bool) { self.permitted = permitted }

    func install(_ asset: LocalMCPDownloadAsset, for selection: LocalMCPAttachmentSelection, request: UUID) -> Bool {
        guard isAuthorized, hasCapacity, items[request] == nil else { return false }
        items[request] = .init(selection: selection, asset: asset)
        return true
    }

    func item(_ id: UUID) -> Item? { isAuthorized ? items[id] : nil }

    func remove(_ id: UUID) { items.removeValue(forKey: id) }
    func revoke() { revoked = true; items.removeAll() }

    func admitBytes(_ count: Int) -> Bool {
        guard isAuthorized, count > 0, count <= 24 * 1024 * 1024 - delivered else { return false }
        delivered += count
        return true
    }
}

@MainActor
@Observable
final class LocalMCPSavedStickers {
    enum AssetID: Hashable { case saved(String), prepared(String) }
    struct Snapshot {
        let revision = UUID().uuidString
        let order: [String]
        let tokens: [String]

        fileprivate init(_ ids: [String]) {
            order = ids
            tokens = ids.map { _ in UUID().uuidString }
        }

        func digest(_ token: String) -> String? {
            guard let index = tokens.firstIndex(of: token) else { return nil }
            return order[index]
        }

        func item(_ index: Int) -> [String: Any] {
            ["id": tokens[index], "position": index + 1]
        }
    }

    private let permitted: () -> Bool
    let allowBytes: Bool
    private var revoked = false
    private var assets: [AssetID: LocalMCPStickerAsset] = [:]
    private(set) var snapshot: Snapshot?
    private(set) var loading = false
    var isAuthorized: Bool { !revoked && permitted() }

    init(allowBytes: Bool = false, permitted: @escaping () -> Bool) {
        self.allowBytes = allowBytes
        self.permitted = permitted
    }

    func install(_ result: StickerLibraryResult) {
        guard isAuthorized, result.isValid, let ids = result.saved else { return }
        if snapshot?.order != ids {
            invalidate()
            snapshot = .init(ids)
        }
    }

    func invalidate() {
        snapshot = nil
        assets = assets.filter { key, _ in if case .prepared = key { return true }; return false }
    }

    func revoke() { revoked = true; snapshot = nil; assets.removeAll() }

    func asset(_ id: AssetID) -> LocalMCPStickerAsset? {
        guard allowBytes, isAuthorized else { return nil }
        if case .saved(let token) = id, snapshot?.digest(token) != assets[id]?.digest { return nil }
        return assets[id]
    }

    func share(_ asset: LocalMCPStickerAsset, as id: AssetID) -> Bool {
        guard allowBytes, isAuthorized, assets[id] == nil, assets.count < 6,
              assets.values.reduce(asset.original.count + asset.preview.count, { $0 + $1.original.count + $1.preview.count })
                <= 4 * 1024 * 1024 else { return false }
        switch id {
        case .saved(let token):
            guard snapshot?.digest(token) == asset.digest else { return false }
        case .prepared(let token):
            guard UUID(uuidString: token) != nil, asset.mime == "image/gif",
                  asset.original.count <= OutgoingSticker.maxBytes else { return false }
        }
        assets[id] = asset
        return true
    }

    func beginLoad() -> Bool {
        guard isAuthorized, !loading else { return false }
        loading = true
        return true
    }

    func endLoad() { loading = false }

    func permitsSend(_ selection: LocalMCPStickerSend) -> Bool {
        isAuthorized && !loading && snapshot?.digest(selection.token) == selection.digest
    }
}

/// The network side can stage requests, never approve them. This inbox and
/// its idempotency index disappear when the corresponding bearer expires.
@MainActor
@Observable
final class LocalMCPRequests {
    enum Payload: Equatable {
        case text(recipient: String, body: String, operation: String)
        case contextText(recipient: String, body: String, operation: String, context: MCPTextContext)
        case share(recipient: String, card: LinkCard, operation: String)
        case recall(receipt: MessageKey, target: RecallTarget)
        case cancelQueuedText(QueuedTextCancellation)
        case conversationRead(ConversationReadBoundary)
        case threadPreference(thread: String, kind: ThreadPreferenceKind, value: Bool)
        case acceptFriend(FriendAcceptanceSelection)
        case discoverFriend(query: String)
        case sendFriend(recipientRef: UUID, peer: String, greeting: String, receipt: ReviewedFriendSend)
        case removeContact(peer: String, operation: String)
        case contactSetting(peer: String, change: LocalMCPContactSetting)
        case groupEdit(GroupChange)
        case createGroup(GroupCreationDraft, operation: String)
        case call(LocalMCPVoiceAction, operation: String)
        case savedSticker(LocalMCPSavedEdit)
        case sendSticker(LocalMCPStickerSend)
        case sendFile(LocalMCPFileSend)
        case stickerMedia(LocalMCPStickerMedia)
        case downloadAttachment(LocalMCPAttachmentSelection)
        case summary(ruleID: UUID, revision: UUID, recipients: Set<String>)
    }

    enum Phase: String {
        case pending = "awaiting_confirmation"
        case working = "processing"
        case reviewDelivery = "awaiting_delivery_confirmation"
        case reviewRemoval = "awaiting_removal_confirmation"
        case reviewPreference = "awaiting_preference_confirmation"
        case reviewContactSetting = "awaiting_contact_setting_confirmation"
        case reviewGroupEdit = "awaiting_group_edit_confirmation"
        case groupEditConfirmed = "group_edit_confirmed"
        case groupEditAlreadyApplied = "group_edit_already_applied"
        case groupEditStale = "group_edit_stale"
        case groupCreated = "group_created"
        case preferenceConfirmed = "preference_confirmed"
        case preferenceAlreadySet = "preference_already_set"
        case preferenceChanged = "preference_changed"
        case ready = "summary_ready"
        case accepted = "service_accepted"
        case recalled
        case queuedTextCancelled = "queued_text_cancelled"
        case queuedTextChanged = "queued_text_no_longer_queued"
        case queuedTextWriteFailed = "queued_text_storage_unavailable"
        case callHandedOff = "phone_approved"
        case callDeclined = "call_declined"
        case callInvitationEnded = "call_invitation_ended"
        case stickerUpdated = "saved_stickers_updated"
        case stickerMediaReady = "sticker_media_ready"
        case attachmentReady = "attachment_ready"
        case attachmentUnavailable = "attachment_unavailable"
        case attachmentCancelled = "attachment_cancelled"
        case contactRemoved = "contact_removed"
        case contactReadback = "awaiting_contact_readback"
        case contactChanged = "contact_changed"
        case contactSettingConfirmed = "contact_setting_confirmed"
        case contactSettingStale = "contact_setting_stale"
        case contactSettingReadback = "contact_setting_awaiting_readback"
        case contactSettingPartial = "contact_setting_partially_confirmed"
        case contactSettingPartialPending = "contact_setting_partial_awaiting_readback"
        case friendFound = "match_found"
        case noFriendMatch = "no_usable_match"
        case partial = "partially_accepted"
        case voicePartial = "voice_partially_accepted"
        case rejected = "service_rejected"
        case uncertain = "result_uncertain"
        case stopped = "not_submitted"
        case declined, expired

        static func delivery(_ phase: DeliveryPhase?) -> Self {
            switch phase {
            case .accepted: .accepted
            case .needsReview, .submitting: .uncertain
            case .rejected: .rejected
            default: .stopped
            }
        }

        static func voiceBatch(_ report: DemoStore.MCPVoiceReport) -> Self {
            if report.confirmed == report.total { return .accepted }
            if report.uncertain { return .uncertain }
            if report.confirmed > 0 { return .voicePartial }
            return report.rejected ? .rejected : .stopped
        }

        static func voiceHandoff(_ result: LocalMCPVoiceHandoff) -> Self {
            switch result {
            case .handedOff: .callHandedOff
            case .notSubmitted, .declined(.notSubmitted): .stopped
            case .declined(.declined): .callDeclined
            case .declined(.ended): .callInvitationEnded
            case .declined(.unconfirmed): .uncertain
            }
        }

        static func recall(_ outcome: RecallOutcome) -> Self {
            switch outcome {
            case .accepted: .recalled
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .needsReview: .uncertain
            }
        }

        static func conversationRead(_ status: ConversationReadStatus) -> Self {
            switch status {
            case .accepted: .accepted
            case .rejected: .rejected
            case .submitting, .needsReview: .uncertain
            case .notSubmitted: .stopped
            }
        }

        static func threadPreference(_ status: GroupEditStatus) -> Self {
            switch status {
            case .confirmed: .preferenceConfirmed
            case .stale: .preferenceChanged
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .needsReview: .uncertain
            }
        }

        static func remark(_ status: ContactRemarkStatus) -> Self {
            switch status {
            case .confirmed: .contactSettingConfirmed
            case .stale: .contactSettingStale
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .awaitingReadback: .contactSettingReadback
            case .submitting, .needsReview: .uncertain
            }
        }

        static func privacy(_ status: ContactPrivacyStatus) -> Self {
            switch status {
            case .confirmed: .contactSettingConfirmed
            case .stale: .contactSettingStale
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .awaitingReadback: .contactSettingReadback
            case .partial: .contactSettingPartial
            case .partialPending: .contactSettingPartialPending
            case .submitting, .needsReview: .uncertain
            }
        }

        static func groupEdit(_ status: GroupEditStatus) -> Self {
            switch status {
            case .confirmed: .groupEditConfirmed
            case .stale: .groupEditStale
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .needsReview: .uncertain
            }
        }

        static func groupCreation(_ status: GroupCreationStatus) -> Self {
            switch status {
            case .created: .groupCreated
            case .rejected: .rejected
            case .needsReview: .uncertain
            case .notSubmitted: .stopped
            }
        }

        static func friend(_ outcome: FriendRequestOutcome) -> Self {
            switch outcome {
            case .accepted: .accepted
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .submitting, .needsReview: .uncertain
            }
        }

        static func removal(_ status: ContactRemovalStatus) -> Self {
            switch status {
            case .confirmed: .contactRemoved
            case .stale: .contactChanged
            case .rejected: .rejected
            case .awaitingReadback: .contactReadback
            case .submitting, .needsReview: .uncertain
            case .notSubmitted: .stopped
            }
        }

        static func sticker(_ status: StickerLibraryOutcome) -> Self {
            switch status {
            case .accepted: .stickerUpdated
            case .rejected: .rejected
            case .notSubmitted: .stopped
            case .needsReview: .uncertain
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id: UUID
        let payload: Payload
        let deadline: ContinuousClock.Instant
        var phase: Phase = .pending
        var jobID: UUID?
        var removalBaseline: ContactRemovalSnapshot?
        var preferenceBaseline: ThreadPreferences?
        var contactSettingBaseline: LocalMCPContactSetting.Baseline?
        var groupEditBaseline: GroupManagementSnapshot?

        var validUntil: ContinuousClock.Instant {
            if case .call(let action, _) = payload, let incoming = action.incoming {
                return min(deadline, incoming.deadline)
            }
            return deadline
        }
    }

    private struct Discovery {
        let request: UUID
        let ref: UUID
        let match: FriendDiscovery
        let expiry: ContinuousClock.Instant
    }

    enum Issue: Error { case scope, busy, conflict }
    private let permitted: () -> Bool
    private var entries: [UUID: Entry] = [:]
    private var byKey: [String: UUID] = [:]
    private(set) var currentID: UUID?
    private(set) var lastPhase: Phase?
    private var revoked = false
    private var discovery: Discovery?

    init(permitted: @escaping () -> Bool) { self.permitted = permitted }

    var current: Entry? { currentID.flatMap { entries[$0] } }
    var isAuthorized: Bool { !revoked && permitted() }

    static func validKey(_ key: String) -> Bool {
        (1...128).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    enum OperationKind: String {
        case text, share, friend, sticker
        case sendSticker = "send-sticker", removeContact = "contact-removal"
        case createGroup = "create-group"
        case sendFile = "send-file"
        case sendImage = "send-image"
        case sendVideo = "send-video"
        case sendVoice = "send-voice"
    }

    static func operation(account: String, key: String, kind: OperationKind = .text) -> String {
        let digest = SHA256.hash(data: Data(("xiaomei.mcp." + kind.rawValue + ".v1\0" + account + "\0" + key).utf8))
        let hex = Array(digest.prefix(16).map { String(format: "%02x", $0) }.joined())
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hex[$0]) }.joined(separator: "-")
    }

    static func callOperation(account: String, key: String) -> String {
        SHA256.hash(data: Data(("xiaomei.mcp.voice.v1\0" + account + "\0" + key).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func stage(_ payload: Payload, key: String, now: ContinuousClock.Instant = .now) throws -> Entry {
        guard isAuthorized, Self.validKey(key) else { throw Issue.scope }
        expire(now: now)
        let indexKey: String
        switch payload {
        case .text, .contextText: indexKey = "text/" + key
        case .share: indexKey = "share/" + key
        case .recall: indexKey = "recall/" + key
        case .cancelQueuedText: indexKey = Self.queuedCancellationIndex(key)
        case .conversationRead: indexKey = "conversation-read/" + key
        case .threadPreference: indexKey = "thread-preference/" + key
        case .acceptFriend: indexKey = "friend/" + key
        case .discoverFriend: indexKey = "discover/" + key
        case .sendFriend: indexKey = "friend-send/" + key
        case .removeContact: indexKey = "contact-removal/" + key
        case .contactSetting: indexKey = "contact-setting/" + key
        case .groupEdit: indexKey = "group-edit/" + key
        case .createGroup: indexKey = "create-group/" + key
        case .call: indexKey = "voice/" + key
        case .savedSticker: indexKey = "sticker/" + key
        case .sendSticker: indexKey = "send-sticker/" + key
        case .sendFile: indexKey = "send-file/" + key
        case .stickerMedia(.prepare): indexKey = "sticker-prepare/" + key
        case .stickerMedia(.saved): indexKey = "sticker-share/" + key
        case .downloadAttachment: indexKey = "attachment-download/" + key
        case .summary: indexKey = "summary/" + key
        }
        if let id = byKey[indexKey], let prior = entries[id] {
            guard prior.payload == payload else { throw Issue.conflict }
            return prior
        }
        guard currentID == nil, entries.count < 40 else { throw Issue.busy }
        let entry = Entry(id: UUID(), payload: payload, deadline: now + .seconds(120))
        entries[entry.id] = entry
        byKey[indexKey] = entry.id
        currentID = entry.id
        lastPhase = nil
        return entry
    }

    func status(_ id: UUID, now: ContinuousClock.Instant = .now) -> Entry? {
        guard isAuthorized else { return nil }
        expire(now: now)
        return entries[id]
    }

    func attachmentStatus(key: String) -> Entry? {
        byKey["attachment-download/" + key].flatMap { status($0) }
    }

    private static func queuedCancellationIndex(_ key: String) -> String { "cancel-queued-text/" + key }

    func queuedCancellationStatus(key: String) -> Entry? {
        byKey[Self.queuedCancellationIndex(key)].flatMap { status($0) }
    }

    // The phone review is the only caller outside synthetic tests. No await
    // separates queue and account checks from the exact durable cancellation.
    func approveQueuedCancellation(_ id: UUID, in store: DemoStore, permitsThread: (String) -> Bool) {
        guard let entry = status(id), case .cancelQueuedText(let target) = entry.payload,
              permitsThread(target.key.threadID), begin(id) != nil else { return }
        guard owns(id), permitsThread(target.key.threadID) else {
            finish(id, as: .stopped)
            return
        }
        let phase: Phase
        switch store.cancelQueuedText(target, confirmedThread: target.key.threadID) {
        case .cancelled: phase = .queuedTextCancelled
        case .noLongerQueued: phase = .queuedTextChanged
        case .storageUnavailable: phase = .queuedTextWriteFailed
        }
        finish(id, as: phase)
    }

    func begin(_ id: UUID, expecting phase: Phase = .pending, now: ContinuousClock.Instant = .now) -> Entry? {
        guard isAuthorized, currentID == id, let entry = status(id, now: now),
              entry.phase == phase, entry.deadline > now,
              [.pending, .reviewDelivery, .reviewRemoval, .reviewPreference, .reviewContactSetting, .reviewGroupEdit].contains(phase)
        else { return nil }
        entries[id]?.phase = .working
        if case .discoverFriend = entry.payload { discovery = nil }
        return entries[id]
    }

    func owns(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        isAuthorized && currentID == id && current?.phase == .working && current.map { $0.deadline > now } == true
    }

    func permitsApprovedCall(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        guard isAuthorized, let entry = entries[id], case .call(let action, _) = entry.payload, entry.deadline > now,
              action.incoming.map({ $0.deadline > now }) ?? true else { return false }
        return entry.phase == .callHandedOff || owns(id, now: now)
    }

    func finishRemovalCheck(_ id: UUID, observed: ContactRemovalSnapshot?, now: ContinuousClock.Instant = .now) {
        guard owns(id, now: now), let entry = entries[id], case .removeContact(let peer, _) = entry.payload
        else { finish(id, as: .expired); return }
        guard let observed, observed.isValid, observed.peer == peer, observed.member else {
            finish(id, as: .stopped); return
        }
        entries[id]?.removalBaseline = observed
        entries[id]?.phase = .reviewRemoval
    }

    func finishPreferenceCheck(_ id: UUID, observed: ThreadPreferences?, own: String, unresolved: Bool,
                               now: ContinuousClock.Instant = .now) {
        guard owns(id, now: now), let entry = entries[id],
              case .threadPreference(let thread, let kind, let desired) = entry.payload
        else { finish(id, as: .expired); return }
        guard let observed, observed.valid(for: thread, own: own) else { finish(id, as: .stopped); return }
        if unresolved { finish(id, as: .uncertain); return }
        guard observed.supports(kind), let current = observed.value(kind) else { finish(id, as: .stopped); return }
        if current == desired { finish(id, as: .preferenceAlreadySet); return }
        entries[id]?.preferenceBaseline = observed
        entries[id]?.phase = .reviewPreference
    }

    func finishContactSettingCheck(_ id: UUID, baseline: LocalMCPContactSetting.Baseline?, unresolved: Bool,
                                   now: ContinuousClock.Instant = .now) {
        guard owns(id, now: now), let entry = entries[id], case .contactSetting(let peer, let change) = entry.payload
        else { finish(id, as: .expired); return }
        guard let baseline else { finish(id, as: .stopped); return }
        if unresolved { finish(id, as: .uncertain); return }
        // Return neither the old value nor a no-change-specific status.
        guard change.accepts(baseline, peer: peer) else { finish(id, as: .stopped); return }
        entries[id]?.contactSettingBaseline = baseline
        entries[id]?.phase = .reviewContactSetting
    }

    func finishGroupEditCheck(_ id: UUID, baseline: GroupManagementSnapshot?, own: String, unresolved: Bool,
                              now: ContinuousClock.Instant = .now) {
        guard owns(id, now: now), let entry = entries[id], case .groupEdit(let change) = entry.payload
        else { finish(id, as: .expired); return }
        guard let baseline, baseline.valid(for: change.room, own: own) else {
            finish(id, as: .stopped); return
        }
        if unresolved { finish(id, as: .uncertain); return }
        if baseline.matches(change) { finish(id, as: .groupEditAlreadyApplied); return }
        guard baseline.permits(change, own: own) else { finish(id, as: .stopped); return }
        entries[id]?.groupEditBaseline = baseline
        entries[id]?.phase = .reviewGroupEdit
    }

    func finishDiscovery(_ id: UUID, match: FriendDiscovery?, now: ContinuousClock.Instant = .now) {
        guard owns(id, now: now), let entry = entries[id], case .discoverFriend(let query) = entry.payload else {
            finish(id, as: .expired); return
        }
        guard let match else { finish(id, as: .noFriendMatch); return }
        guard match.query == query, match.isValid else { finish(id, as: .stopped); return }
        discovery = .init(request: id, ref: UUID(), match: match, expiry: now + .seconds(90))
        finish(id, as: .friendFound)
    }

    func discoveryResult(for id: UUID, now: ContinuousClock.Instant = .now) -> (peer: String, ref: UUID?)? {
        guard isAuthorized, let discovery, discovery.request == id, now < discovery.expiry else { return nil }
        return (discovery.match.peer, discovery.match.reference == nil ? nil : discovery.ref)
    }

    func friendMatch(_ ref: UUID, now: ContinuousClock.Instant = .now) -> FriendDiscovery? {
        guard isAuthorized, let discovery, discovery.ref == ref, now < discovery.expiry,
              discovery.match.reference != nil else { return nil }
        return discovery.match
    }

    func finish(_ id: UUID, as phase: Phase, job: UUID? = nil) {
        guard !revoked, currentID == id, entries[id]?.phase == .working else { return }
        if case .sendFriend = entries[id]?.payload { discovery = nil }
        entries[id]?.jobID = job
        if phase == .reviewDelivery, let job, owns(id) {
            entries[id]?.phase = .reviewDelivery
            entries[id]?.jobID = job
        } else {
            end(id, as: phase == .reviewDelivery ? .expired : phase)
        }
    }

    func decline(_ id: UUID) {
        guard isAuthorized, currentID == id, current?.phase != .working else { return }
        end(id, as: .declined)
    }

    func expire(now: ContinuousClock.Instant = .now) {
        guard let entry = current, entry.validUntil <= now, entry.phase != .working else { return }
        end(entry.id, as: .expired)
    }

    private func end(_ id: UUID, as phase: Phase) {
        entries[id]?.removalBaseline = nil
        entries[id]?.preferenceBaseline = nil
        entries[id]?.contactSettingBaseline = nil
        entries[id]?.groupEditBaseline = nil
        entries[id]?.phase = phase
        currentID = nil
        lastPhase = phase
    }

    func revoke() {
        revoked = true
        discovery = nil
        entries.removeAll()
        byKey.removeAll()
        currentID = nil
        lastPhase = nil
    }
}

#if os(iOS)
import AVKit
import SwiftUI
import UIKit

@MainActor
struct LocalMCPReviewSection: View {
    let queue: LocalMCPRequests
    let grantedThreads: Set<String>
    var archiveThreads: Set<String> = []
    let store: DemoStore
    let workspace: NativeWorkspace
    let summaries: LocalScheduledSummary?
    let savedStickers: LocalMCPSavedStickers?
    let downloads: LocalMCPAttachmentDownloads?
    var fileUploads: LocalMCPFileUploads? = nil
    @State private var friendPrivacy = FriendPrivacy()
    @State private var stickerFrames: StickerFrames?
    @State private var stickerToSend: (request: UUID, draft: OutgoingSticker)?
    @State private var stickerPreviewError = false
    @State private var stickerPreviewRequest: UUID?
    @State private var mediaDraft: LocalMCPStickerAsset?
    @State private var stickerMaker: MakerRoute?
    @State private var attachmentTask: Task<Void, Never>?
    @State private var imagePreviewRequest: UUID?
    @State private var imagePreview: (request: UUID, picture: MCPPreparedPicture)?
    @State private var imagePreviewError = false
    @State private var videoPreviewRequest: UUID?
    @State private var videoPreview: (request: UUID, payload: MCPPreparedVideo)?
    @State private var videoPreviewError = false
    @State private var videoPlayer: AVPlayer?
    @State private var voicePreviewRequest: UUID?
    @State private var voicePreview: (request: UUID, payload: MCPPreparedVoice)?
    @State private var voicePreviewError = false
    @State private var voicePlayer = VoicePlayer()
    @State private var voicePlaybackError = false

    private struct MakerRoute: Identifiable { let id: UUID }

    var body: some View {
        Section {
            if let entry = queue.current {
                switch entry.phase {
                case .pending:
                    review(entry)
                case .working:
                    if case .downloadAttachment = entry.payload {
                        ProgressView("正在下载并校验附件…")
                        Button("取消本次下载", role: .cancel) { attachmentTask?.cancel() }
                    } else if case .sendFile(let selection) = entry.payload, selection.kind == .voice,
                              let progress = store.voiceSendProgress, progress.recipient == selection.recipient {
                        ProgressView("已确认 \(progress.confirmed)/\(progress.total) 段",
                                     value: Double(progress.confirmed), total: Double(progress.total))
                    } else {
                        ProgressView("正在处理已确认请求…")
                    }
                case .reviewDelivery:
                    reviewDelivery(entry)
                case .reviewRemoval:
                    reviewRemoval(entry)
                case .reviewPreference:
                    reviewThreadPreference(entry)
                case .reviewContactSetting:
                    reviewContactSetting(entry)
                case .reviewGroupEdit:
                    reviewGroupEdit(entry)
                default:
                    EmptyView()
                }
                if entry.phase != .working {
                    Button("拒绝此请求", role: .destructive) { queue.decline(entry.id) }
                }
            } else if let last = queue.lastPhase {
                Text(label(last)).foregroundStyle(.secondary)
            } else {
                Text("等待客户端提出请求。").foregroundStyle(.secondary)
            }
        } header: {
            Text("在 iPhone 上确认")
        } footer: {
            Text("每次仅审核一条。关闭接入或请求过期后，未确认的操作不会继续。")
        }
        .task(id: queue.currentID) {
            guard let request = queue.current else { return }
            do { try await ContinuousClock().sleep(until: request.validUntil) } catch { return }
            if case .downloadAttachment = request.payload { attachmentTask?.cancel() }
            queue.expire()
        }
        .onChange(of: queue.currentID) {
            fileUploads?.releaseInactiveReview(queue.currentID)
            imagePreviewRequest = nil
            imagePreview = nil
            imagePreviewError = false
            clearVideoPreview()
            clearVoicePreview()
            if queue.current == nil { attachmentTask?.cancel(); attachmentTask = nil }
            friendPrivacy = .init()
            stickerFrames = nil
            stickerToSend = nil
            stickerPreviewError = false
            stickerPreviewRequest = nil
            mediaDraft = nil
            if stickerMaker?.id != queue.currentID { stickerMaker = nil }
        }
        .onDisappear { attachmentTask?.cancel(); clearVideoPreview(); clearVoicePreview() }
        .task(id: stickerPreviewRequest) {
            if let id = stickerPreviewRequest { await previewSticker(id) }
        }
        .task(id: imagePreviewRequest) {
            if let id = imagePreviewRequest { await previewImageSend(id) }
        }
        .task(id: videoPreviewRequest) {
            if let id = videoPreviewRequest { await previewVideoSend(id) }
        }
        .task(id: voicePreviewRequest) {
            if let id = voicePreviewRequest { await previewVoiceSend(id) }
        }
        .task(id: voicePlayer.playing) {
            while voicePlayer.playing && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                if !Task.isCancelled { voicePlayer.tick() }
            }
        }
        .onChange(of: workspace.voiceDisplay != nil || workspace.incomingCallNotice != nil || workspace.incomingConference != nil) {
            if workspace.voiceDisplay != nil || workspace.incomingCallNotice != nil || workspace.incomingConference != nil {
                voicePlayer.stop()
            }
        }
        .sheet(item: $stickerMaker) { route in
            StickerMakerPanel(recipient: nil, workspace: nil) { draft in
                sharePreparedSticker(draft, request: route.id)
            }
        }
    }

    @ViewBuilder private func review(_ entry: LocalMCPRequests.Entry) -> some View {
        switch entry.payload {
        case .text(let recipient, let body, _) where eligible(recipient):
            contact(recipient)
            Text(verbatim: body).textSelection(.enabled)
                .accessibilityLabel("待发送的文字：" + body)
            Button("确认向此会话发送文字") { approveText(entry.id) }
        case .contextText(let recipient, let body, _, let context)
            where eligible(recipient) && store.permitsMCPTextContext(context, to: recipient):
            contact(recipient)
            if let original = context.quote {
                GroupBox("引用原消息") {
                    Text(verbatim: original.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if context.everyone {
                Label("会通知群内所有人", systemImage: "person.3").font(.subheadline.weight(.semibold))
            } else if !context.members.isEmpty {
                LabeledContent("提醒成员") {
                    Text(verbatim: context.members.map(\.displayName).joined(separator: "、"))
                }
            }
            Text(verbatim: body).textSelection(.enabled).accessibilityLabel("待发送的文字：" + body)
            Button(context.everyone ? "确认 @ 所有人并发送" : "确认向此会话发送") { approveText(entry.id) }
        case .cancelQueuedText(let target) where eligible(target.key.threadID):
            contact(target.key.threadID)
            Label("取消待发送文字", systemImage: "arrow.uturn.backward.circle").font(.headline)
            if store.queuedTextCancellation(target.key, in: target.key.threadID) == target,
               let body = store.currentCopyableChatText(for: target.key) {
                LabeledContent("加入队列") {
                    Text(Date(timeIntervalSince1970: TimeInterval(target.delivery.createdAt)),
                         format: .dateTime.month().day().hour().minute().second())
                }
                Text(verbatim: body).textSelection(.enabled)
                Text("仅取消这一条尚未提交的本机任务，不会向微信发送任何内容。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认取消这条发送", role: .destructive) {
                    guard let scope = workspace.shortcutDraftScope(store: store) else { return }
                    queue.approveQueuedCancellation(entry.id, in: store) { thread in
                        eligible(thread) && workspace.shortcutDraftScope(store: store) == scope
                    }
                }
                .disabled(workspace.shortcutDraftScope(store: store) == nil)
            } else {
                Text("这条任务已不在待提交状态，没有取消。请查看发送任务。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .conversationRead(let boundary):
            contact(boundary.thread)
            Label("同步会话已读", systemImage: "checkmark.bubble").font(.headline)
            LabeledContent("已读截至") {
                Text(Date(timeIntervalSince1970: TimeInterval(boundary.throughTime)),
                     format: .dateTime.year().month().day().hour().minute().second())
            }
            if eligible(boundary.thread), store.conversationReadBoundary(boundary.thread) == boundary {
                LabeledContent("此会话本机未读", value: String(store.unread(in: boundary.thread)))
                Text("将把这个位置及之前的消息标为本机已读，并向微信发送一次同步通知。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认同步此会话的已读") { approveConversationRead(entry.id, boundary: boundary) }
                    .disabled(workspace.reviewedReadScope(store: store) == nil)
            } else {
                Label("会话或已读位置已变化，请拒绝后重新请求。", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .threadPreference(let thread, let kind, let value) where eligible(thread):
            contact(thread)
            Label(kind.action(value), systemImage: kind.symbol).font(.headline)
            Text("先读取微信端最新设置。这一步不会更改置顶或免打扰。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("核对微信会话设置") { checkThreadPreference(entry.id, thread: thread) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        case .share(let recipient, let card, _) where eligible(recipient):
            contact(recipient)
            Text(verbatim: card.headline).font(.headline)
            if let summary = card.summary { Text(verbatim: summary).textSelection(.enabled) }
            if let url = card.url {
                LabeledContent("完整网址") { Text(verbatim: url).textSelection(.enabled) }
            }
            if let thumb = card.thumbnailURL {
                LabeledContent("缩略图网址") { Text(verbatim: thumb).textSelection(.enabled) }
            }
            Text("审核不会打开网址或下载缩略图。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认向此会话发送链接") { approveShare(entry.id) }
        case .recall(let key, let target)
            where eligible(key.threadID) && store.mcpRecallAccess(key) == .eligible(key, target):
            contact(key.threadID)
            if let row = store.snapshot.messages.first(where: { $0.key == key }) {
                let preview = LocalConversationReader.project(row, id: "", in: store)
                LabeledContent("发送时间", value: row.date.formatted(date: .abbreviated, time: .shortened))
                Text(verbatim: preview.body).textSelection(.enabled)
                if preview.bodyTruncated { Text("以上为部分内容。").font(.caption).foregroundStyle(.secondary) }
            }
            Text("撤回只影响这条消息，无法收回对方已经看到或保存的内容。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认撤回这条消息", role: .destructive) { approveRecall(entry.id) }
        case .acceptFriend(let selection):
            if let event = store.reviewedFriendRequest(selection) {
                LabeledContent("申请账号", value: event.peer)
                LabeledContent("申请时间", value: event.date.formatted(date: .abbreviated, time: .shortened))
                if !event.greeting.isEmpty { Text(verbatim: event.greeting).textSelection(.enabled) }
                friendPrivacyControls
                Text("接受好友不会把此联系人的会话加入 MCP 授权范围。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认接受此好友申请") { approveFriend(entry.id) }
            } else {
                Label("好友申请已变化或不再可接受", systemImage: "exclamationmark.circle")
            }
        case .discoverFriend(let query):
            LabeledContent("查找的微信号", value: query)
            Text("仅向微信查找这个号，不会发送申请或读取手机通讯录。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认查找微信号") { approveDiscovery(entry.id) }
        case .sendFriend(let ref, let peer, let greeting, _):
            if queue.friendMatch(ref)?.peer == peer {
                LabeledContent("微信返回的账号", value: peer)
                if !greeting.isEmpty { Text(verbatim: greeting).textSelection(.enabled) }
                friendPrivacyControls
                Text("将向这个账号发出好友申请，不会向客户端开放新会话。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认向这个账号发送好友申请") { approveFriendSend(entry.id) }
            } else {
                Label("查找结果已失效，请重新查找", systemImage: "exclamationmark.circle")
            }
        case .removeContact(let peer, _) where store.isCachedOrdinaryContact(peer):
            contact(peer)
            Text("客户端请求删除此联系人。先向微信核对好友状态；此步骤不会删除联系人。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("核对好友状态") { checkRemoval(entry.id) }
        case .contactSetting(let peer, let change) where store.isCachedOrdinaryContact(peer):
            contact(peer)
            Label(change.title, systemImage: "person.badge.shield.checkmark").font(.headline)
            Text("先读取微信端现有设置。这一步不会保存更改，读到的内容不会返回给客户端。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("在 iPhone 上核对设置") { checkContactSetting(entry.id) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        case .groupEdit(let change) where groupEditEligible(change):
            contact(change.room)
            Label(change.kind.title, systemImage: change.kind.symbol).font(.headline)
            Text("先读取微信端最新群资料。这一步不会更改群聊。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("核对微信群资料") { checkGroupEdit(entry.id) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        case .createGroup(let draft, _) where canReviewGroupCreation(draft):
            Label("新建群聊", systemImage: "person.2.badge.plus").font(.headline)
            LabeledContent("群名称") { Text(verbatim: draft.name ?? "不指定") }
            LabeledContent("拟邀请的联系人", value: "\(draft.members.count) 位")
            ForEach(draft.members, id: \.self) { member in
                LabeledContent(store.localConversationDisplayName(member), value: member).font(.footnote)
            }
            Text("提交前会向微信核对整份名单。新群不会自动加到当前接入授权。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认按这份名单创建群聊") { approveGroupCreation(entry.id) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        case .call(let action, _) where eligible(action.thread):
            reviewVoice(entry.id, action: action)
        case .savedSticker(let proposal) where permitsSticker(proposal):
            reviewSticker(entry.id, proposal: proposal)
        case .sendSticker(let selection) where permitsStickerSend(selection):
            contact(selection.recipient)
            Label("发送这张收藏表情", systemImage: "face.smiling").font(.headline)
            if let position = savedStickers?.snapshot?.tokens.firstIndex(of: selection.token) {
                LabeledContent("收藏列表", value: "第 \(position + 1) 项")
            }
            if let item = stickerToSend, item.request == entry.id, item.draft.id == selection.digest {
                AnimatedSticker(frames: item.draft.frames).frame(width: 120, height: 120)
                    .accessibilityLabel("将要发送的表情")
                Text("只发送给上面的会话，不向 MCP 客户端共享原件。").font(.footnote).foregroundStyle(.secondary)
                Button("确认发送这张表情") { approveStickerSend(entry.id, selection: selection) }
            } else if stickerPreviewError {
                Label("无法载入可发送的 GIF 表情", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("重新载入") {
                    stickerPreviewError = false
                    stickerPreviewRequest = nil
                    Task { await previewSticker(entry.id) }
                }
            } else if stickerPreviewRequest == entry.id {
                ProgressView("正在读取表情…")
            } else {
                Button("在 iPhone 上预览") { stickerPreviewRequest = entry.id }
            }
        case .sendFile(let selection) where eligible(selection.recipient) &&
                fileUploads?.permitsSend(selection, request: entry.id) == true:
            contact(selection.recipient)
            if case .image(let quality) = selection.kind {
                reviewImageSend(entry.id, selection: selection, quality: quality)
            } else if case .video(let quality) = selection.kind {
                reviewVideoSend(entry.id, selection: selection, quality: quality)
            } else if selection.kind == .voice {
                reviewVoiceSend(entry.id, selection: selection)
            } else {
                Label("发送客户端提供的文件", systemImage: "doc.badge.arrow.up").font(.headline)
                LabeledContent("文件名") { Text(verbatim: selection.identity.name).textSelection(.enabled) }
                LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(selection.identity.count), countStyle: .file))
                DisclosureGroup("已校验的 SHA‑256") {
                    Text(verbatim: selection.identity.sha256).font(.caption.monospaced()).textSelection(.enabled)
                }
                Text("将按原件发送，不会在 iPhone 上打开文件。只发送你信任的客户端提供的附件。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认发送此文件") { approveFileSend(entry.id, selection: selection) }
                    .disabled(workspace.summaryDeliveryScope(store: store) == nil)
            }
        case .stickerMedia(let media) where savedStickers?.allowBytes == true:
            reviewStickerMedia(entry.id, media: media)
        case .downloadAttachment(let selection) where downloads?.isAuthorized == true:
            reviewAttachment(entry.id, selection: selection)
        case .summary where currentRule(entry) != nil:
            if let rule = currentRule(entry) {
                Text(verbatim: rule.title).font(.headline)
                ForEach(rule.sources.sorted(), id: \.self) { id in contact(id) }
                Text(rule.externalModelRevision == nil ? "在本机生成，不会发送文字。" :
                     "按此规则原先的授权发出摘录，由外部模型生成预览；不会发送微信文字。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("确认生成预览") { approvePreview(entry.id) }
            }
        default:
            Label("来源、收件人或规则已不可用", systemImage: "exclamationmark.circle")
        }
    }

    @ViewBuilder private func reviewDelivery(_ entry: LocalMCPRequests.Entry) -> some View {
        if let board = summaries, let job = board.jobs.first(where: { $0.id == entry.jobID }),
           currentRule(entry) != nil, case .summary(_, _, let recipients) = entry.payload,
           !recipients.isEmpty, recipients.allSatisfy(eligible),
           let body = board.manualDeliveryText(job, store: store) {
            ForEach(recipients.sorted(), id: \.self) { id in contact(id) }
            Text(verbatim: body).textSelection(.enabled)
            Button("确认向以上会话发送摘要") { approveDelivery(entry.id, body: body) }
        } else {
            Label("本次摘要或收件人已不可用", systemImage: "exclamationmark.circle")
        }
    }

    @ViewBuilder private func reviewThreadPreference(_ entry: LocalMCPRequests.Entry) -> some View {
        if case .threadPreference(let thread, let kind, let value) = entry.payload, eligible(thread),
           let baseline = entry.preferenceBaseline, let current = baseline.value(kind),
           store.threadPreferences(for: thread) == baseline, store.pendingThreadPreference(thread) == nil {
            contact(thread)
            Label(kind.action(value), systemImage: kind.symbol).font(.headline)
            LabeledContent("微信当前状态", value: current ? "已开启" : "未开启")
            LabeledContent("将改为", value: value ? "开启" : "关闭")
            if baseline.unfolds(kind, to: value) {
                Label("此操作也会把群聊移出折叠列表。", systemImage: "rectangle.expand.vertical")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("确认" + kind.action(value)) { approveThreadPreference(entry.id) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else {
            Label("会话设置已变化，请拒绝后重新申请。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func reviewContactSetting(_ entry: LocalMCPRequests.Entry) -> some View {
        if case .contactSetting(let peer, let change) = entry.payload, contactSettingAvailable(peer),
           let baseline = entry.contactSettingBaseline, change.accepts(baseline, peer: peer) {
            contact(peer)
            Label(change.title, systemImage: "person.badge.shield.checkmark").font(.headline)
            switch (change, baseline) {
            case (.remark(let desired), .remark(let current)):
                LabeledContent("当前备注") { Text(verbatim: current.remark.isEmpty ? "无备注" : current.remark) }
                LabeledContent("新备注") { Text(verbatim: desired.isEmpty ? "清除备注" : desired) }
            case (.privacy(let field, let value), .privacy(let current)):
                LabeledContent("当前设置", value: field.isOn(current.settings) ? "已开启" : "已关闭")
                LabeledContent("将改为", value: value ? "开启" : "关闭")
                Text(field == .chatsOnly ? "保留两项原有的朋友圈限制。" : "其他朋友权限不变。")
                    .font(.footnote).foregroundStyle(.secondary)
            default: EmptyView()
            }
            Button("确认保存") { approveContactSetting(entry.id) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else {
            Label("联系人状态已变化或仍有待核对的操作。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func reviewGroupEdit(_ entry: LocalMCPRequests.Entry) -> some View {
        if case .groupEdit(let change) = entry.payload, let baseline = entry.groupEditBaseline,
           groupEditEligible(change), store.pendingGroupEdit(change.room) == nil,
           baseline.permits(change, own: workspace.account) {
            contact(change.room)
            Label(change.kind.title, systemImage: change.kind.symbol).font(.headline)
            if let name = change.name {
                let current = change.kind == .myName ? baseline.myName : baseline.title
                if let current, !current.isEmpty { LabeledContent("当前名称") { Text(verbatim: current) } }
                LabeledContent("新名称") { Text(verbatim: name.isEmpty ? "清除群昵称" : name) }
            }
            if !change.members.isEmpty {
                let names = Dictionary(uniqueKeysWithValues: baseline.roster.members.map { ($0.id, $0.displayName) })
                LabeledContent("涉及成员", value: "\(change.members.count) 人")
                ForEach(change.members, id: \.self) { peer in
                    LabeledContent(names[peer] ?? store.localConversationDisplayName(peer), value: peer).font(.footnote)
                }
            }
            if change.kind == .clearAnnouncement, let announcement = baseline.announcement {
                DisclosureGroup("查看将清空的公告") { Text(verbatim: announcement).textSelection(.enabled) }
            }
            if change.kind == .leave {
                Text("仅退出这个群聊，保留 iPhone 上的聊天记录。").font(.footnote).foregroundStyle(.secondary)
            }
            Button("确认" + change.kind.title, role: change.kind.destructive ? .destructive : nil) {
                approveGroupEdit(entry.id)
            }
            .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else {
            Label("群聊状态已变化或仍有待核对的操作。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func reviewRemoval(_ entry: LocalMCPRequests.Entry) -> some View {
        if case .removeContact(let peer, _) = entry.payload, entry.removalBaseline?.peer == peer,
           store.isCachedOrdinaryContact(peer) {
            contact(peer)
            Text("微信已确认这是你的好友。删除会解除好友关系，但会保留本机聊天记录。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认删除联系人", role: .destructive) { approveRemoval(entry.id) }
        } else {
            Label("好友状态已变化，请重新核对", systemImage: "exclamationmark.circle")
        }
    }

    @ViewBuilder private func reviewVoice(_ id: UUID, action: LocalMCPVoiceAction) -> some View {
        contact(action.thread)
        let confirmation: String = switch action.intent {
        case .dial: "确认拨打语音通话"
        case .answer: "确认接听这通语音来电"
        case .decline: "确认拒接这通语音来电"
        case .start: "确认发起群语音"
        case .join: "确认加入群语音"
        case .invite: "确认邀请以下成员"
        case .hangup: "确认结束本机通话"
        }
        let members: [String] = switch action.intent {
        case .start(let members), .invite(_, let members): members
        default: []
        }
        if !members.isEmpty, let roster = store.roster(for: action.thread) {
            let rows = Dictionary(uniqueKeysWithValues: roster.members.map { ($0.id, $0) })
            Text("邀请 \(members.count) 人").font(.subheadline.weight(.medium))
            ForEach(members, id: \.self) { peer in
                LabeledContent(rows[peer]?.displayName ?? "群成员", value: peer)
                    .font(.footnote)
            }
        }
        if action.name == "decline" {
            Text("只拒接这通来电，不会启用麦克风或摄像头。")
                .font(.footnote).foregroundStyle(.secondary)
        } else if case .hangup = action.intent {
            Text("只结束这台 iPhone 的通话；不会解散群通话。")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("语音留在 iPhone，MCP 客户端不会收到麦克风或通话音频。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if let notice = action.incoming, !workspace.currentReviewedIncomingCall(notice, thread: action.thread, store: store) {
            Label("这通来电已结束或发生变化。", systemImage: "clock.badge.exclamationmark")
                .font(.footnote).foregroundStyle(.secondary)
        } else if action.needsMicrophone && !workspace.callMicAllowed {
            Label("需要麦克风权限。请先关闭接入，再启用权限。", systemImage: "mic.slash")
        } else {
            Button(confirmation, role: ["hangup", "decline"].contains(action.name) ? .destructive : nil) { approveVoice(id) }
        }
    }

    @ViewBuilder private func reviewSticker(_ id: UUID, proposal: LocalMCPSavedEdit) -> some View {
        let position = proposal.expected?.firstIndex(of: proposal.edit.id).map { $0 + 1 }
        let title: String = switch proposal.edit {
        case .save: "收藏这条表情"
        case .move: "调整收藏顺序"
        case .remove: "从收藏移除"
        default: "表情操作"
        }
        Label(title, systemImage: "face.smiling").font(.headline)
        if let key = proposal.original { contact(key.threadID) }
        if proposal.preparation != nil { Text("本次接入中由你制作的 GIF").font(.subheadline) }
        if let position { LabeledContent("当前", value: "第 \(position) 项") }
        if case .move(_, let anchor) = proposal.edit {
            if let anchor, let index = proposal.expected?.firstIndex(of: anchor) {
                LabeledContent("移到", value: "当前第 \(index + 1) 项之后")
            } else {
                LabeledContent("移到", value: "收藏列表最前")
            }
        }
        if let stickerFrames {
            AnimatedSticker(frames: stickerFrames).frame(width: 120, height: 120)
                .accessibilityLabel("将要操作的表情")
        } else if stickerPreviewError {
            Label("无法预览该表情", systemImage: "exclamationmark.circle").font(.footnote)
        } else if stickerPreviewRequest == id {
            ProgressView("正在读取表情…")
        } else {
            Button("在 iPhone 上预览") { stickerPreviewRequest = id }
        }
        Text(proposal.action == "remove" ? "不删除聊天中的原表情。" :
                proposal.preparation == nil ? "操作收藏表情，不会发送消息。" : "仅将这个 GIF 上传到微信收藏，不会发送消息。")
            .font(.footnote).foregroundStyle(.secondary)
        Button("确认" + title, role: proposal.action == "remove" ? .destructive : nil) {
            approveSticker(id)
        }
    }

    private func permitsSticker(_ proposal: LocalMCPSavedEdit) -> Bool {
        guard let savedStickers, savedStickers.isAuthorized, !savedStickers.loading else { return false }
        if let prepared = proposal.preparation {
            return savedStickers.asset(.prepared(prepared))?.digest == proposal.edit.id
        }
        if let source = proposal.original {
            guard eligible(source.threadID), let row = store.localReadMessage(source, thread: source.threadID),
                  !row.outgoing, let sticker = store.sticker(for: source) else { return false }
            return sticker.digest == proposal.edit.id && sticker.protectedPacket != nil
        }
        return proposal.expected != nil && savedStickers.snapshot?.order == proposal.expected
    }

    private func previewSticker(_ id: UUID) async {
        guard let entry = queue.status(id), entry.phase == .pending,
              let scope = workspace.shortcutDraftScope(store: store) else { return }
        let eligible = {
            queue.status(id)?.phase == .pending && workspace.shortcutDraftScope(store: store) == scope
        }
        do {
            switch entry.payload {
            case .sendSticker(let selection):
                let permitted = { eligible() && permitsStickerSend(selection) }
                guard permitted() else { return }
                let data = try await workspace.librarySticker(id: selection.digest, permitted: permitted)
                let draft = try await Task.detached { try OutgoingSticker(data) }.value
                if !Task.isCancelled, permitted(), draft.id == selection.digest { stickerToSend = (id, draft) }
            case .savedSticker(let proposal):
                let permitted = { eligible() && permitsSticker(proposal) }
                guard permitted() else { return }
                let data: Data
                if let source = proposal.original {
                    data = try await workspace.downloadSticker(source, permits: permitted)
                } else if let prepared = proposal.preparation, let asset = savedStickers?.asset(.prepared(prepared)) {
                    data = asset.original
                } else {
                    data = try await workspace.librarySticker(id: proposal.edit.id, permitted: permitted)
                }
                let frames = try await Task.detached { try StickerFrames.decode(data, onlyGIF: false) }.value
                if !Task.isCancelled, permitted() { stickerFrames = frames }
            case .stickerMedia(.saved(let token, let digest)):
                let permitted = { eligible() && permitsSavedAsset(token: token, digest: digest) }
                guard permitted() else { return }
                let data = try await workspace.librarySticker(id: digest, permitted: permitted)
                let asset = try await Task.detached { try LocalMCPStickerAsset(data, expected: digest) }.value
                if !Task.isCancelled, permitted() { mediaDraft = asset }
            default:
                return
            }
        } catch {
            if !Task.isCancelled, eligible() { stickerPreviewError = true }
        }
    }

    private func permitsStickerSend(_ selection: LocalMCPStickerSend) -> Bool {
        eligible(selection.recipient) && savedStickers?.permitsSend(selection) == true
    }

    private func approveFileSend(_ id: UUID, selection: LocalMCPFileSend) {
        guard selection.kind == .file, let scope = workspace.summaryDeliveryScope(store: store), eligible(selection.recipient),
              let fileUploads, let file = fileUploads.file(selection, request: id),
              queue.status(id)?.payload == .sendFile(selection), queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(selection.recipient) && fileUploads.permitsSend(selection, request: id) &&
                workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedFileDriver(account: workspace.account) { intent in
            await workspace.submitReviewedFile(intent, scope: scope, store: store, operation: selection.operation,
                                               recipient: selection.recipient, identity: selection.identity, permitted: allowed)
        }
        Task {
            let result = await store.submitMCPFile(file, identity: selection.identity, operation: selection.operation,
                                                   to: selection.recipient, permitted: allowed, using: driver)
            queue.finish(id, as: .delivery(result))
            fileUploads.releaseInactiveReview(queue.currentID)
        }
    }

    @ViewBuilder private func reviewImageSend(_ id: UUID, selection: LocalMCPFileSend, quality: MCPPictureQuality) -> some View {
        Label("发送客户端提供的图片", systemImage: "photo").font(.headline)
        LabeledContent("图片名称") { Text(verbatim: selection.identity.name).textSelection(.enabled) }
        LabeledContent("发送规格", value: quality.title)
        if let preview = imagePreview, preview.request == id {
            Image(decorative: preview.picture.thumbnail, scale: 1, orientation: .up)
                .resizable().scaledToFit().frame(maxHeight: 230)
                .accessibilityLabel("将要发送的图片")
            if preview.picture.photo.picture.convertedToJPEG {
                Text("此格式将转为全尺寸 JPEG 发送。").font(.footnote).foregroundStyle(.secondary)
            } else if quality == .original {
                Text("JPEG 原图可能包含拍摄信息。").font(.footnote).foregroundStyle(.secondary)
            }
            if preview.picture.photo.firstFrameOnly {
                Text("动画只发送首帧。").font(.footnote).foregroundStyle(.secondary)
            }
            Button("确认发送" + quality.title) { approveImageSend(id, selection: selection, prepared: preview.picture) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else if imagePreviewError {
            Label("这张图片无法预览，不会发送。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        } else if imagePreviewRequest == id {
            ProgressView("正在生成本机预览…")
        } else {
            Button("在 iPhone 上预览图片") { imagePreviewRequest = id }
        }
    }

    private func previewImageSend(_ id: UUID) async {
        guard let entry = queue.status(id), entry.phase == .pending,
              case .sendFile(let selection) = entry.payload, case .image(let quality) = selection.kind,
              eligible(selection.recipient), let scope = workspace.shortcutDraftScope(store: store),
              let file = fileUploads?.file(selection, request: id) else { return }
        let allowed = {
            queue.status(id)?.phase == .pending && eligible(selection.recipient) &&
                workspace.shortcutDraftScope(store: store) == scope && fileUploads?.permitsSend(selection, request: id) == true
        }
        let identity = selection.identity
        let worker = Task.detached(priority: .userInitiated) {
            try MCPPreparedPicture.prepare(file, identity: identity, quality: quality)
        }
        do {
            let picture = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled, allowed() { imagePreview = (id, picture) }
        } catch {
            if !Task.isCancelled, allowed() { imagePreviewError = true }
        }
    }

    private func approveImageSend(_ id: UUID, selection: LocalMCPFileSend, prepared: MCPPreparedPicture) {
        guard case .image(let quality) = selection.kind, prepared.quality == quality, prepared.identity == selection.identity,
              let scope = workspace.summaryDeliveryScope(store: store), eligible(selection.recipient),
              fileUploads?.permitsSend(selection, request: id) == true,
              queue.status(id)?.payload == .sendFile(selection), queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(selection.recipient) && fileUploads?.permitsSend(selection, request: id) == true &&
                workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedPictureDriver(account: workspace.account) { intent in
            await workspace.submitReviewedPicture(intent, scope: scope, store: store, operation: selection.operation,
                                                  recipient: selection.recipient, prepared: prepared, permitted: allowed)
        }
        Task {
            let result = await store.submitMCPPicture(prepared, operation: selection.operation, to: selection.recipient,
                                                      permitted: allowed, using: driver)
            queue.finish(id, as: .delivery(result))
            fileUploads?.releaseInactiveReview(queue.currentID)
        }
    }

    private func clearVideoPreview() {
        videoPlayer?.pause()
        videoPlayer = nil
        videoPreviewRequest = nil
        videoPreview = nil
        videoPreviewError = false
    }

    @ViewBuilder private func reviewVideoSend(_ id: UUID, selection: LocalMCPFileSend, quality: VideoKind) -> some View {
        Label("发送客户端提供的视频", systemImage: "video").font(.headline)
        LabeledContent("视频名称") { Text(verbatim: selection.identity.name).textSelection(.enabled) }
        LabeledContent("发送规格", value: quality.title)
        if let preview = videoPreview, preview.request == id {
            LabeledContent("时长", value: preview.payload.video.summary.durationLabel ?? "")
            if let videoPlayer {
                VideoPlayer(player: videoPlayer).aspectRatio(16/9, contentMode: .fit)
                    .accessibilityLabel("将要发送的视频预览")
            } else if let poster = UIImage(data: preview.payload.video.poster) {
                Image(uiImage: poster).resizable().scaledToFit().frame(maxHeight: 180)
                    .accessibilityLabel("视频封面")
            }
            Text(quality == .original ? "在本机预览兼容副本；发送时保留视频原件，可能包含拍摄信息。" : "标准版按本机转码后的内容发送。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认发送" + quality.title + "视频") { approveVideoSend(id, selection: selection, prepared: preview.payload) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else if videoPreviewError {
            Label("无法准备这段视频，未发送。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        } else if videoPreviewRequest == id {
            ProgressView("正在生成本机视频预览…")
        } else {
            Button("在 iPhone 上预览视频") { videoPreviewRequest = id }
        }
    }

    private func previewVideoSend(_ id: UUID) async {
        guard let entry = queue.status(id), entry.phase == .pending,
              case .sendFile(let selection) = entry.payload, case .video(let quality) = selection.kind,
              eligible(selection.recipient), let scope = workspace.shortcutDraftScope(store: store),
              let file = fileUploads?.file(selection, request: id) else { return }
        let allowed = {
            queue.status(id)?.phase == .pending && eligible(selection.recipient) &&
                workspace.shortcutDraftScope(store: store) == scope && fileUploads?.permitsSend(selection, request: id) == true
        }
        let identity = selection.identity
        let worker = Task.detached(priority: .userInitiated) {
            try await MCPPreparedVideo.prepare(file, identity: identity, quality: quality)
        }
        do {
            let video = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled, allowed() {
                let player = AVPlayer(playerItem: AVPlayerItem(asset: video.playback.asset))
                player.allowsExternalPlayback = false
                videoPlayer = player
                videoPreview = (id, video)
            }
        } catch {
            if !Task.isCancelled, allowed() { videoPreviewError = true }
        }
    }

    private func approveVideoSend(_ id: UUID, selection: LocalMCPFileSend, prepared: MCPPreparedVideo) {
        guard case .video(let quality) = selection.kind, prepared.quality == quality, prepared.identity == selection.identity,
              let scope = workspace.summaryDeliveryScope(store: store), eligible(selection.recipient),
              fileUploads?.permitsSend(selection, request: id) == true,
              queue.status(id)?.payload == .sendFile(selection), queue.begin(id) != nil else { return }
        videoPlayer?.pause()
        let allowed = {
            queue.owns(id) && eligible(selection.recipient) && fileUploads?.permitsSend(selection, request: id) == true &&
                workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedVideoDriver(account: workspace.account) { intent in
            await workspace.submitReviewedVideo(intent, scope: scope, store: store, operation: selection.operation,
                                                recipient: selection.recipient, prepared: prepared, permitted: allowed)
        }
        Task {
            let result = await store.submitMCPVideo(prepared, operation: selection.operation, to: selection.recipient,
                                                    permitted: allowed, using: driver)
            queue.finish(id, as: .delivery(result))
            fileUploads?.releaseInactiveReview(queue.currentID)
        }
    }

    private func clearVoicePreview() {
        voicePlayer.stop()
        voicePreviewRequest = nil
        voicePreview = nil
        voicePreviewError = false
        voicePlaybackError = false
    }

    @ViewBuilder private func reviewVoiceSend(_ id: UUID, selection: LocalMCPFileSend) -> some View {
        Label("发送客户端提供的语音", systemImage: "waveform").font(.headline)
        LabeledContent("音频名称") { Text(verbatim: selection.identity.name).textSelection(.enabled) }
        if let preview = voicePreview, preview.request == id {
            let recording = preview.payload.recording
            LabeledContent("时长", value: VoiceWave.duration(Double(recording.durationMS) / 1000))
            LabeledContent("将发送的语音", value: "\(recording.partCount) 段")
            Button {
                guard voicePlayer.playing || workspace.summaryDeliveryScope(store: store) != nil else { return }
                do {
                    if voicePlayer.playing { voicePlayer.pause() }
                    else if voicePlayer.duration > 0 { try voicePlayer.resume() }
                    else { try voicePlayer.start(recording.wav) }
                    voicePlaybackError = false
                } catch { voicePlaybackError = true }
            } label: {
                Label(voicePlayer.playing ? "暂停试听" : "在 iPhone 上试听",
                      systemImage: voicePlayer.playing ? "pause.fill" : "play.fill")
            }
            .disabled(!voicePlayer.playing && workspace.summaryDeliveryScope(store: store) == nil)
            if voicePlaybackError {
                Text("暂时无法播放试听。").font(.footnote).foregroundStyle(.secondary)
            }
            Text("将发送微信原生语音，不会启用麦克风。若中途停止，已确认的段落不会重发。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认按顺序发送语音") { approveVoiceSend(id, selection: selection, prepared: preview.payload) }
                .disabled(workspace.summaryDeliveryScope(store: store) == nil)
        } else if voicePreviewError {
            Label("无法准备这段音频，未发送。", systemImage: "exclamationmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        } else if voicePreviewRequest == id {
            ProgressView("正在准备本机试听…")
        } else {
            Button("准备语音试听") { voicePreviewRequest = id }
        }
    }

    private func previewVoiceSend(_ id: UUID) async {
        guard let entry = queue.status(id), entry.phase == .pending,
              case .sendFile(let selection) = entry.payload, selection.kind == .voice,
              eligible(selection.recipient), let scope = workspace.shortcutDraftScope(store: store),
              let file = fileUploads?.file(selection, request: id) else { return }
        let allowed = {
            queue.status(id)?.phase == .pending && eligible(selection.recipient) &&
                workspace.shortcutDraftScope(store: store) == scope && fileUploads?.permitsSend(selection, request: id) == true
        }
        let identity = selection.identity
        let worker = Task.detached(priority: .userInitiated) { try MCPPreparedVoice.prepare(file, identity: identity) }
        do {
            let voice = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled, allowed() { voicePreview = (id, voice) }
        } catch {
            if !Task.isCancelled, allowed() { voicePreviewError = true }
        }
    }

    private func approveVoiceSend(_ id: UUID, selection: LocalMCPFileSend, prepared: MCPPreparedVoice) {
        guard selection.kind == .voice, prepared.identity == selection.identity,
              let scope = workspace.summaryDeliveryScope(store: store), eligible(selection.recipient),
              fileUploads?.permitsSend(selection, request: id) == true,
              queue.status(id)?.payload == .sendFile(selection), queue.begin(id) != nil else { return }
        voicePlayer.stop()
        let allowed = {
            queue.owns(id) && eligible(selection.recipient) && fileUploads?.permitsSend(selection, request: id) == true &&
                workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedVoiceSendDriver(account: workspace.account) { intent in
            await workspace.submitReviewedVoice(intent, scope: scope, store: store, operation: selection.operation,
                                                recipient: selection.recipient, prepared: prepared, permitted: allowed)
        }
        Task {
            _ = await store.submitMCPVoice(prepared, operation: selection.operation, to: selection.recipient,
                                         permitted: allowed, using: driver)
            let receipt = store.mcpVoiceReceipt(operation: selection.operation, to: selection.recipient, identity: selection.identity)
            let phase: LocalMCPRequests.Phase
            switch receipt {
            case .recorded(let report): phase = .voiceBatch(report)
            case .absent: phase = .stopped
            case .conflict: phase = .uncertain
            }
            queue.finish(id, as: phase)
            fileUploads?.releaseInactiveReview(queue.currentID)
        }
    }

    private func approveStickerSend(_ id: UUID, selection: LocalMCPStickerSend) {
        guard let item = stickerToSend, item.request == id, item.draft.id == selection.digest,
              let savedStickers, permitsStickerSend(selection),
              let scope = workspace.summaryDeliveryScope(store: store),
              queue.status(id)?.payload == .sendSticker(selection), queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && permitsStickerSend(selection) && workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedStickerDriver(account: workspace.account) { intent in
            await workspace.submitMCPSticker(intent, scope: scope, store: store, operation: selection.operation,
                                             recipient: selection.recipient, digest: selection.digest, permits: allowed)
        }
        Task {
            do {
                let saved = try await workspace.stickerLibrary(["command": "saved"], permitted: allowed)
                savedStickers.install(saved)
                guard saved.saved?.contains(selection.digest) == true, allowed() else {
                    queue.finish(id, as: .stopped); return
                }
                let result = await store.submitMCPSticker(item.draft, operation: selection.operation, to: selection.recipient,
                                                          permitted: allowed, using: driver)
                queue.finish(id, as: .delivery(result))
            } catch {
                queue.finish(id, as: .stopped)
            }
        }
    }

    private func permitsSavedAsset(token: String, digest: String) -> Bool {
        guard let shelf = savedStickers, shelf.isAuthorized, shelf.allowBytes, !shelf.loading else { return false }
        return shelf.snapshot?.digest(token) == digest
    }

    @ViewBuilder private func reviewStickerMedia(_ id: UUID, media: LocalMCPStickerMedia) -> some View {
        switch media {
        case .prepare:
            Label("制作一张临时表情", systemImage: "sparkles").font(.headline)
            Text("你可以从照片或文件选择素材和片段。只有按下「共享 GIF」，客户端才能读取结果。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("选择素材并制作") { stickerMaker = .init(id: id) }
        case .saved(let token, let digest):
            if permitsSavedAsset(token: token, digest: digest) {
                Label("共享收藏表情", systemImage: "face.smiling").font(.headline)
                if let index = savedStickers?.snapshot?.tokens.firstIndex(of: token) {
                    LabeledContent("收藏列表", value: "第 \(index + 1) 项")
                }
                if let draft = mediaDraft, draft.digest == digest, let image = UIImage(data: draft.preview) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 112)
                        .accessibilityLabel("将要共享的表情采样预览")
                    Text("授权后，本次接入的客户端可保存原件。你可以随时关闭接入。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("共享预览与原件") { shareSavedSticker(id, token: token, digest: digest, draft: draft) }
                } else if stickerPreviewError {
                    Button("表情读取失败，重试") {
                        stickerPreviewError = false
                        stickerPreviewRequest = nil
                        Task { await previewSticker(id) }
                    }
                } else if stickerPreviewRequest == id {
                    ProgressView("正在读取表情…")
                } else {
                    Button("载入表情，先在本机查看") { stickerPreviewRequest = id }
                }
            } else {
                Label("收藏列表已变化，无法共享", systemImage: "exclamationmark.circle")
            }
        }
    }

    private func shareSavedSticker(_ id: UUID, token: String, digest: String, draft: LocalMCPStickerAsset) {
        guard draft.digest == digest, permitsSavedAsset(token: token, digest: digest), let shelf = savedStickers,
              let entry = queue.status(id), entry.payload == .stickerMedia(.saved(token: token, digest: digest)),
              queue.begin(id) != nil else { return }
        queue.finish(id, as: shelf.share(draft, as: .saved(token)) ? .stickerMediaReady : .stopped)
    }

    private func sharePreparedSticker(_ draft: OutgoingSticker, request id: UUID) {
        guard let shelf = savedStickers, shelf.isAuthorized, shelf.allowBytes,
              let entry = queue.status(id), entry.payload == .stickerMedia(.prepare),
              queue.begin(id) != nil else { stickerMaker = nil; return }
        stickerMaker = nil
        Task {
            let asset = try? await Task.detached { try LocalMCPStickerAsset(draft.original, expected: draft.id) }.value
            guard queue.owns(id), let asset, shelf.share(asset, as: .prepared(id.uuidString)) else {
                queue.finish(id, as: .stopped); return
            }
            queue.finish(id, as: .stickerMediaReady)
        }
    }

    @ViewBuilder private func reviewAttachment(_ id: UUID, selection: LocalMCPAttachmentSelection) -> some View {
        if let row = attachmentRow(selection) {
            contact(selection.key.threadID)
            if selection.scope == .archive {
                Label("来自账号归档授权", systemImage: "archivebox").font(.subheadline)
            }
            if selection.isQuoted { Label("引用消息内嵌的媒体", systemImage: "quote.bubble").font(.subheadline) }
            LabeledContent("附件版本", value: selection.title)
            LabeledContent("消息时间", value: row.date.formatted(date: .abbreviated, time: .shortened))
            if let file = row.attachedFile { Text(verbatim: file.name).font(.subheadline) }
            if let count = selection.byteCount {
                Text(ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text("只下载这一份附件。校验后，客户端可保存最多 8 MiB 的副本。不会发送消息或标记已读。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("确认下载并共享") { approveAttachment(id, selection: selection) }
        } else {
            Label("消息已撤回或附件已变化", systemImage: "exclamationmark.circle")
        }
    }

    private func attachmentRow(_ selection: LocalMCPAttachmentSelection) -> ChatMessage? {
        let authorized = selection.scope == .archive ? archiveThreads : grantedThreads
        guard authorized.contains(selection.key.threadID),
              let row = store.localReadMessage(selection.key, thread: selection.key.threadID),
              selection.isCurrent(row, in: store) else { return nil }
        return row
    }

    private func approveAttachment(_ id: UUID, selection: LocalMCPAttachmentSelection) {
        guard let downloads, downloads.isAuthorized, downloads.hasCapacity,
              let scope = workspace.summaryDeliveryScope(store: store), attachmentRow(selection) != nil,
              let entry = queue.status(id), entry.payload == .downloadAttachment(selection),
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && downloads.isAuthorized && attachmentRow(selection) != nil &&
                workspace.shortcutDraftScope(store: store) == scope
        }
        attachmentTask = Task {
            do {
                let asset = try await workspace.downloadForMCP(selection, store: store, scope: scope, permitted: allowed)
                guard !Task.isCancelled, allowed(), downloads.install(asset, for: selection, request: id) else {
                    queue.finish(id, as: Task.isCancelled ? .attachmentCancelled : .attachmentUnavailable); return
                }
                queue.finish(id, as: .attachmentReady)
            } catch {
                queue.finish(id, as: Task.isCancelled ? .attachmentCancelled : .attachmentUnavailable)
            }
        }
    }

    private func contact(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            let name = store.localConversationDisplayName(id)
            Text(verbatim: name).font(.subheadline.weight(.semibold))
            if name != id { Text(verbatim: id).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var friendPrivacyControls: some View {
        DisclosureGroup("朋友圈权限（可选）") {
            Toggle("仅聊天", isOn: $friendPrivacy.chatsOnly)
            if !friendPrivacy.chatsOnly {
                Toggle("不让对方看我的朋友圈", isOn: $friendPrivacy.hideMyPosts)
                Toggle("不看对方的朋友圈", isOn: $friendPrivacy.hideTheirPosts)
            }
        }
        .onChange(of: friendPrivacy.chatsOnly) { _, value in
            if value { friendPrivacy.hideMyPosts = false; friendPrivacy.hideTheirPosts = false }
        }
    }

    private func eligible(_ thread: String) -> Bool {
        grantedThreads.contains(thread) && store.canReadLocalThread(thread)
    }

    private func currentRule(_ entry: LocalMCPRequests.Entry) -> LocalSummaryRule? {
        guard let summaries, summaries.account == store.snapshot.account,
              case .summary(let id, let revision, let recipients) = entry.payload,
              let rule = summaries.rules.first(where: { $0.id == id && $0.revision == revision }),
              rule.sources.allSatisfy(eligible), recipients.allSatisfy(eligible),
              recipients.isEmpty || Set(rule.autoRecipients ?? []) == recipients else { return nil }
        return rule
    }

    private func approveText(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id) else { return }
        let recipient: String, body: String, operation: String, context: MCPTextContext
        switch entry.payload {
        case .text(let to, let text, let key):
            (recipient, body, operation, context) = (to, text, key, .init())
        case .contextText(let to, let text, let key, let frozen):
            (recipient, body, operation, context) = (to, text, key, frozen)
        default: return
        }
        guard eligible(recipient), store.permitsMCPTextContext(context, to: recipient), queue.begin(id) != nil else { return }
        let allowed = { queue.owns(id) && eligible(recipient) && workspace.summaryDeliveryScope(store: store) == scope }
        let driver = MCPReviewedTextDriver(account: workspace.account) { intent in
            await workspace.submitShortcutDraft(intent, scope: scope, store: store, permitsSource: {
                allowed() && store.ownsMCPText(intent, operation: operation, to: recipient, body: body, context: context)
            })
        }
        Task {
            let result = await store.submitMCPText(operation: operation, to: recipient, body: body, context: context,
                                                   permitted: allowed, using: driver)
            queue.finish(id, as: .delivery(result))
        }
    }

    private func approveShare(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .share(let recipient, let card, let operation) = entry.payload, eligible(recipient),
              queue.begin(id) != nil else { return }
        let allowed = { queue.owns(id) && eligible(recipient) && workspace.summaryDeliveryScope(store: store) == scope }
        let driver = MCPReviewedShareDriver(account: workspace.account) { intent in
            guard intent.delivery.operation == operation, intent.card == card, intent.confirmedRecipient == recipient
            else { return .notSubmitted }
            return await workspace.submitReviewedLink(intent, scope: scope, store: store, permits: allowed)
        }
        Task {
            let result = await store.submitMCPShare(operation: operation, to: recipient, card: card, permitted: allowed, using: driver)
            queue.finish(id, as: .delivery(result))
        }
    }

    private func approveConversationRead(_ id: UUID, boundary: ConversationReadBoundary) {
        guard let scope = workspace.reviewedReadScope(store: store), eligible(boundary.thread),
              store.conversationReadBoundary(boundary.thread) == boundary,
              queue.status(id)?.payload == .conversationRead(boundary),
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(boundary.thread) &&
                workspace.reviewedReadScope(store: store) == scope &&
                store.conversationReadBoundary(boundary.thread) == boundary
        }
        let driver = MCPReviewedReadDriver(account: workspace.account) { attempt in
            guard attempt.boundary == boundary else {
                return .init(.notSubmitted, operation: attempt.operation, boundary: attempt.boundary)
            }
            return await workspace.submitReviewedConversationRead(attempt, scope: scope, store: store, permitted: allowed)
        }
        Task {
            let result = await store.syncConversationRead(boundary, confirmedThread: boundary.thread,
                                                           permitted: allowed, using: driver)
            queue.finish(id, as: .conversationRead(result))
        }
    }

    private func approveRecall(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .recall(let key, let target) = entry.payload, eligible(key.threadID),
              store.mcpRecallAccess(key) == .eligible(key, target), queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(key.threadID) && workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedRecallDriver(account: workspace.account) { frozen, thread in
            guard frozen == target, thread == key.threadID else { return .notSubmitted }
            return await workspace.recallReviewedMessage(frozen, confirmedThread: thread, scope: scope, store: store,
                                                         permits: allowed)
        }
        Task {
            guard allowed() else { queue.finish(id, as: .stopped); return }
            let result = await store.requestRecall(target, from: key, confirmedThread: key.threadID, using: driver)
            queue.finish(id, as: .recall(result))
        }
    }

    private func approveFriend(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .acceptFriend(let selection) = entry.payload, let event = store.reviewedFriendRequest(selection),
              queue.begin(id) != nil else { return }
        let privacy = friendPrivacy
        let allowed = { queue.owns(id) && workspace.summaryDeliveryScope(store: store) == scope }
        let driver = MCPReviewedFriendDriver(account: workspace.account) { record, frozen, confirmedPrivacy in
            guard frozen == event, confirmedPrivacy == privacy else { return .notSubmitted }
            return await workspace.submitReviewedFriendAcceptance(record, request: frozen, privacy: confirmedPrivacy,
                                                                  scope: scope, store: store, permits: allowed)
        }
        Task {
            guard allowed(), store.reviewedFriendRequest(selection) == event else {
                queue.finish(id, as: .stopped); return
            }
            let result = await store.acceptFriend(event, privacy: privacy, using: driver)
            queue.finish(id, as: .friend(result))
        }
    }

    private func approveDiscovery(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .discoverFriend(let query) = entry.payload, queue.begin(id) != nil else { return }
        let allowed = { queue.owns(id) && workspace.shortcutDraftScope(store: store) == scope }
        Task {
            do {
                let match = try await workspace.discoverFriend(query, permitted: allowed)
                queue.finishDiscovery(id, match: match)
            } catch FriendIssue.noUsableMatch {
                queue.finishDiscovery(id, match: nil)
            } catch {
                queue.finish(id, as: .stopped)
            }
        }
    }

    private func approveFriendSend(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .sendFriend(let ref, let peer, let greeting, let receipt) = entry.payload,
              let match = queue.friendMatch(ref), match.peer == peer, queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && queue.friendMatch(ref) == match && workspace.shortcutDraftScope(store: store) == scope
        }
        let privacy = friendPrivacy
        Task {
            let result = await workspace.submitFriend(match, greeting: greeting, privacy: privacy,
                                                      reviewed: receipt, permitted: allowed)
            queue.finish(id, as: .friend(result))
        }
    }

    private func contactSettingAvailable(_ peer: String) -> Bool {
        store.isCachedOrdinaryContact(peer) && store.contactRemarkAttempt(for: peer) == nil &&
            store.contactPrivacyAttempt(for: peer) == nil && store.contactRemovalAttempt(for: peer) == nil
    }

    private func checkContactSetting(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .contactSetting(let peer, let change) = entry.payload,
              store.isCachedOrdinaryContact(peer), store.contactRemovalAttempt(for: peer) == nil,
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && store.isCachedOrdinaryContact(peer) && workspace.shortcutDraftScope(store: store) == scope
        }
        Task {
            let baseline: LocalMCPContactSetting.Baseline?
            switch change {
            case .remark:
                baseline = (try? await workspace.loadContactRemark(peer, permitted: allowed)).map { .remark($0) }
            case .privacy:
                baseline = (try? await workspace.loadContactPrivacy(peer, permitted: allowed)).map { .privacy($0) }
            }
            queue.finishContactSettingCheck(id, baseline: allowed() ? baseline : nil, unresolved: !contactSettingAvailable(peer))
        }
    }

    private func approveContactSetting(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .contactSetting(let peer, let change) = entry.payload, contactSettingAvailable(peer),
              let baseline = entry.contactSettingBaseline, change.accepts(baseline, peer: peer),
              queue.begin(id, expecting: .reviewContactSetting) != nil else { return }
        let allowed = {
            queue.owns(id) && store.isCachedOrdinaryContact(peer) && workspace.summaryDeliveryScope(store: store) == scope
        }
        Task {
            switch (change, baseline) {
            case (.remark(let desired), .remark(let current)):
                let driver = MCPReviewedRemarkDriver(account: workspace.account) { claim in
                    guard claim.peer == peer, claim.expectedVersion == current.version, claim.desired == desired
                    else { return .init(.notSubmitted) }
                    return await workspace.submitReviewedContactRemark(claim, scope: scope, store: store, permitted: allowed)
                }
                let result = await store.updateContactRemark(from: current, desired: desired, permitted: allowed, using: driver)
                queue.finish(id, as: .remark(result.status))
            case (.privacy(let field, let value), .privacy(let current)):
                guard let desired = field.desired(value, from: current.settings) else {
                    queue.finish(id, as: .stopped); return
                }
                let driver = MCPReviewedPrivacyDriver(account: workspace.account) { claim in
                    guard claim.peer == peer, claim.expectedVersion == current.version, claim.desired == desired
                    else { return .init(.notSubmitted) }
                    return await workspace.submitReviewedContactPrivacy(claim, scope: scope, store: store, permitted: allowed)
                }
                let result = await store.updateContactPrivacy(from: current, desired: desired, permitted: allowed, using: driver)
                queue.finish(id, as: .privacy(result.status))
            default:
                queue.finish(id, as: .stopped)
            }
        }
    }

    private func groupEditEligible(_ change: GroupChange, duringWrite: Bool = false) -> Bool {
        let claimedLeave = duringWrite && change.kind == .leave && grantedThreads.contains(change.room) &&
            store.isKnownIdentity(change.room) && !store.isGroupDeparted(change.room) &&
            store.pendingGroupEdit(change.room)?.change == change
        return (eligible(change.room) || claimedLeave) &&
            (change.kind != .add || change.members.allSatisfy(store.isCachedOrdinaryContact))
    }

    private func canReviewGroupCreation(_ draft: GroupCreationDraft) -> Bool {
        draft.isValid(own: workspace.account) && !store.creatingGroup && !store.isGroupCreationHeld(draft) &&
            draft.members.allSatisfy { store.isCachedOrdinaryContact($0) && store.canMessageIdentity($0) }
    }

    private func approveGroupCreation(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .createGroup(let draft, let operation) = entry.payload, canReviewGroupCreation(draft),
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && workspace.summaryDeliveryScope(store: store) == scope &&
                draft.members.allSatisfy { store.isCachedOrdinaryContact($0) && store.canMessageIdentity($0) }
        }
        let driver = MCPReviewedGroupCreationDriver(account: workspace.account) { attempt in
            guard attempt.operation == operation, attempt.draft == draft else {
                return .init(.notSubmitted, operation: attempt.operation)
            }
            return await workspace.submitReviewedGroupCreation(attempt, scope: scope, store: store, permitted: allowed)
        }
        Task {
            let result = await store.createGroup(draft, reviewedOperation: operation, permitted: allowed, using: driver)
            queue.finish(id, as: .groupCreation(result.status))
        }
    }

    private func checkGroupEdit(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .groupEdit(let change) = entry.payload, groupEditEligible(change),
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && groupEditEligible(change) && workspace.shortcutDraftScope(store: store) == scope
        }
        Task {
            let baseline = try? await workspace.loadGroupManagement(change.room, permitted: allowed)
            queue.finishGroupEditCheck(id, baseline: allowed() ? baseline : nil, own: workspace.account,
                                     unresolved: store.pendingGroupEdit(change.room) != nil)
        }
    }

    private func approveGroupEdit(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .groupEdit(let change) = entry.payload, groupEditEligible(change),
              store.pendingGroupEdit(change.room) == nil, let baseline = entry.groupEditBaseline,
              baseline.permits(change, own: workspace.account),
              queue.begin(id, expecting: .reviewGroupEdit) != nil else { return }
        let allowed = {
            queue.owns(id) && groupEditEligible(change, duringWrite: true) && workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedGroupEditDriver(account: workspace.account) { attempt in
            guard attempt.change == change, attempt.expectedVersion == baseline.version else {
                return .init(.notSubmitted, operation: attempt.operation)
            }
            return await workspace.submitReviewedGroupEdit(attempt, scope: scope, store: store, permitted: allowed)
        }
        Task {
            let result = await store.editGroup(change, from: baseline, permitted: allowed, using: driver)
            queue.finish(id, as: .groupEdit(result.status))
        }
    }

    private func checkThreadPreference(_ id: UUID, thread: String) {
        guard eligible(thread), let scope = workspace.summaryDeliveryScope(store: store),
              let entry = queue.status(id), case .threadPreference(let expected, _, _) = entry.payload,
              expected == thread, queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(thread) && workspace.shortcutDraftScope(store: store) == scope
        }
        Task {
            let baseline = try? await workspace.loadThreadPreferences(thread, permitted: allowed)
            queue.finishPreferenceCheck(id, observed: allowed() ? baseline : nil, own: workspace.account,
                                        unresolved: store.pendingThreadPreference(thread) != nil)
        }
    }

    private func approveThreadPreference(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .threadPreference(let thread, let kind, let value) = entry.payload, eligible(thread),
              let baseline = entry.preferenceBaseline, baseline == store.threadPreferences(for: thread),
              store.pendingThreadPreference(thread) == nil, queue.begin(id, expecting: .reviewPreference) != nil else { return }
        let allowed = {
            queue.owns(id) && eligible(thread) && workspace.summaryDeliveryScope(store: store) == scope &&
                store.threadPreferences(for: thread) == baseline
        }
        let driver = MCPReviewedPreferenceDriver(account: workspace.account) { attempt in
            guard attempt.thread == thread, attempt.kind == kind, attempt.value == value,
                  attempt.expectedVersion == baseline.version, attempt.requireUnfold == baseline.unfolds(kind, to: value)
            else { return .init(.notSubmitted, operation: attempt.operation) }
            return await workspace.submitReviewedThreadPreference(attempt, scope: scope, store: store, permitted: allowed)
        }
        Task {
            let result = await store.changeThreadPreference(kind, to: value, from: baseline, permitted: allowed, using: driver)
            queue.finish(id, as: .threadPreference(result.status))
        }
    }

    private func checkRemoval(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .removeContact(let peer, _) = entry.payload, store.isCachedOrdinaryContact(peer),
              queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && store.isCachedOrdinaryContact(peer) && workspace.shortcutDraftScope(store: store) == scope
        }
        Task {
            let observed = try? await workspace.loadContactRemoval(peer, permitted: allowed)
            queue.finishRemovalCheck(id, observed: observed)
        }
    }

    private func approveRemoval(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .removeContact(let peer, let operation) = entry.payload,
              let baseline = entry.removalBaseline, baseline.isValid, baseline.member, baseline.peer == peer,
              store.isCachedOrdinaryContact(peer), queue.begin(id, expecting: .reviewRemoval) != nil else { return }
        let allowed = {
            queue.owns(id) && store.isCachedOrdinaryContact(peer) && workspace.summaryDeliveryScope(store: store) == scope
        }
        let driver = MCPReviewedRemovalDriver(account: workspace.account) { attempt in
            guard attempt.peer == peer, attempt.operation == operation, attempt.expectedVersion == baseline.version
            else { return .init(.notSubmitted) }
            return await workspace.submitContactRemoval(attempt, permitted: allowed)
        }
        Task {
            guard allowed() else { queue.finish(id, as: .stopped); return }
            let result = await store.removeContact(from: baseline, reviewedOperation: operation, using: driver)
            queue.finish(id, as: .removal(result.status))
        }
    }

    private func approveVoice(_ id: UUID) {
        guard let scope = workspace.shortcutDraftScope(store: store), let entry = queue.status(id),
              case .call(let action, let operation) = entry.payload, eligible(action.thread),
              action.incoming.map({ workspace.currentReviewedIncomingCall($0, thread: action.thread, store: store) }) ?? true,
              queue.begin(id) != nil else { return }
        let allowed = { queue.permitsApprovedCall(id) && eligible(action.thread) }
        Task {
            let handoff = await workspace.performMCPVoice(action, operation: operation, scope: scope,
                                                          store: store, permitted: allowed)
            queue.finish(id, as: .voiceHandoff(handoff))
        }
    }

    private func approveSticker(_ id: UUID) {
        guard let scope = workspace.summaryDeliveryScope(store: store), let entry = queue.status(id),
              case .savedSticker(let proposal) = entry.payload, let shelf = savedStickers,
              permitsSticker(proposal), queue.begin(id) != nil else { return }
        let allowed = {
            queue.owns(id) && permitsSticker(proposal) && workspace.shortcutDraftScope(store: store) == scope
        }
        Task {
            let prepared: OutgoingSticker?
            if let ref = proposal.preparation, let asset = shelf.asset(.prepared(ref)) {
                prepared = try? await Task.detached { try OutgoingSticker(asset.original) }.value
            } else { prepared = nil }
            let (outcome, result) = await workspace.changeStickerLibraryForMCP(proposal, prepared: prepared,
                                                                                store: store, scope: scope, permitted: allowed)
            if shelf.isAuthorized {
                if let result, result.saved != nil { shelf.install(result) }
                else if outcome == .needsReview { shelf.invalidate() }
            }
            queue.finish(id, as: .sticker(outcome))
        }
    }

    private func approvePreview(_ id: UUID) {
        guard let entry = queue.status(id), let board = summaries, let rule = currentRule(entry),
              case .summary(_, _, let recipients) = entry.payload,
              queue.begin(id) != nil else { return }
        let allowed = { queue.owns(id) && currentRule(entry) != nil }
        guard let plan = SummaryGenerationPlan.select(rule: rule, board: board, store: store,
                                                       workspace: workspace, allowed: allowed) else {
            queue.finish(id, as: .stopped); return
        }
        Task {
            guard let result = await board.previewJob(rule, store: store, permitted: plan.permitted,
                                                      generate: plan.generate), result.phase == .ready else {
                queue.finish(id, as: .stopped); return
            }
            queue.finish(id, as: recipients.isEmpty ? .ready : .reviewDelivery, job: result.id)
        }
    }

    private func approveDelivery(_ id: UUID, body: String) {
        guard let entry = queue.status(id), entry.phase == .reviewDelivery, let board = summaries,
              let job = entry.jobID, currentRule(entry) != nil, case .summary(_, _, let recipients) = entry.payload,
              let scope = workspace.summaryDeliveryScope(store: store),
              let selection = board.prepareManual(job, recipients: recipients, store: store) else { return }
        guard selection.body == body, queue.begin(id, expecting: .reviewDelivery) != nil else {
            board.cancelManual(selection.id); return
        }
        let allowed = { queue.owns(id) && currentRule(entry) != nil && workspace.summaryDeliveryScope(store: store) == scope }
        Task {
            let saved = await board.deliverManually(selection, store: store, permitted: allowed, send: { intent, permission in
                await workspace.submitSummaryDelivery(intent, scope: scope, store: store, permits: permission)
            })
            let receipts = recipients.map { store.scheduledSummaryReceipt(job, batch: selection.id, to: $0) }
            let result: LocalMCPRequests.Phase
            if !saved { result = .stopped }
            else if receipts.allSatisfy({ $0 == .accepted }) { result = .accepted }
            else if receipts.contains(.accepted) { result = .partial }
            else if receipts.contains(.needsReview) { result = .uncertain }
            else if receipts.contains(.rejected) { result = .rejected }
            else { result = .stopped }
            queue.finish(id, as: result, job: job)
        }
    }

    private func label(_ phase: LocalMCPRequests.Phase) -> String {
        switch phase {
        case .accepted: "微信服务端已接受。"
        case .recalled: "微信已确认撤回。"
        case .callHandedOff: "已交给通话界面处理；请查看实际通话状态。"
        case .callDeclined: "微信已确认拒接。"
        case .callInvitationEnded: "这通来电已结束。"
        case .stickerUpdated: "已核对微信收藏列表。"
        case .stickerMediaReady: "表情已共享，仅在本次接入中可读取。"
        case .attachmentReady: "附件已校验，仅在本次接入中可读取。"
        case .attachmentUnavailable: "未能共享附件。来源可能已变化、不可下载，或超出大小限制。"
        case .attachmentCancelled: "下载已取消。"
        case .queuedTextCancelled: "已取消这条待发送文字；未提交给微信。"
        case .queuedTextChanged: "任务已不在待提交状态，没有取消。"
        case .queuedTextWriteFailed: "本机未能保存取消记录；没有取消。"
        case .contactRemoved: "好友关系已解除，聊天记录仍保留。"
        case .contactReadback: "微信已受理，等待同步好友状态。"
        case .contactChanged: "好友状态已变化，未删除联系人。"
        case .contactSettingConfirmed: "已核对：联系人设置已保存。"
        case .contactSettingStale: "微信端的设置已变化，未保存此次更改。"
        case .contactSettingReadback: "微信已受理，请重新读取设置核对。"
        case .contactSettingPartial: "微信确认了部分更改，请在联系人设置中核对。"
        case .contactSettingPartialPending: "部分更改待核对，不会自动重试。"
        case .groupEditConfirmed: "已核对：群聊更改已生效。"
        case .groupEditAlreadyApplied: "当前群状态已符合要求，未重复提交。"
        case .groupEditStale: "微信端群资料已变化，未提交更改。"
        case .groupCreated: "微信已确认创建群聊。实际成员以群资料为准；接入范围未改变。"
        case .preferenceConfirmed: "已核对：会话设置已更改。"
        case .preferenceAlreadySet: "微信端已是此设置，未重复提交。"
        case .preferenceChanged: "微信端会话设置已变化，未提交更改。"
        case .friendFound: "查找完成。发送好友申请还需要单独确认。"
        case .noFriendMatch: "没有可用的查找结果。"
        case .partial: "部分收件人的请求已提交，请到摘要历史核对。"
        case .voicePartial: "仅部分语音已确认发送，其余不会自动重试。"
        case .rejected: "微信服务端拒绝了请求。"
        case .ready: "预览已生成，可在摘要历史查看。"
        case .uncertain: "结果待确认，请到本机任务核对；不会重试。"
        case .declined: "已拒绝此请求。"
        case .expired: "请求已过期。"
        case .stopped: "未提交或没有可用结果。"
        default: "没有待确认请求。"
        }
    }
}

@MainActor
private struct MCPReviewedTextDriver: TextSubmissionDriver {
    let account: String
    let perform: (TextSubmission) async -> TextSubmissionOutcome
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedShareDriver: LinkSubmissionDriver {
    let account: String
    let perform: (LinkSubmission) async -> TextSubmissionOutcome
    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedStickerDriver: StickerSubmissionDriver {
    let account: String
    let perform: (StickerSubmission) async -> TextSubmissionOutcome
    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedFileDriver: FileSubmissionDriver {
    let account: String
    let perform: (FileSubmission) async -> TextSubmissionOutcome
    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedPictureDriver: PictureSubmissionDriver {
    let account: String
    let perform: (PictureSubmission) async -> TextSubmissionOutcome
    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedVideoDriver: VideoSubmissionDriver {
    let account: String
    let perform: (VideoSubmission) async -> TextSubmissionOutcome
    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedVoiceSendDriver: VoiceSubmissionDriver {
    let account: String
    let perform: (VoiceSubmission) async -> TextSubmissionOutcome
    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome { await perform(intent) }
}

@MainActor
private struct MCPReviewedReadDriver: ConversationReadDriver {
    let account: String
    let perform: (ConversationReadAttempt) async -> ConversationReadResult
    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedPreferenceDriver: ThreadPreferenceDriver {
    let account: String
    let perform: (ThreadPreferenceAttempt) async -> ThreadPreferenceResult
    func submitThreadPreference(_ attempt: ThreadPreferenceAttempt) async -> ThreadPreferenceResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedRemarkDriver: ContactRemarkDriver {
    let account: String
    let perform: (ContactRemarkAttempt) async -> ContactRemarkResult
    func submitContactRemark(_ attempt: ContactRemarkAttempt) async -> ContactRemarkResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedPrivacyDriver: ContactPrivacyDriver {
    let account: String
    let perform: (ContactPrivacyAttempt) async -> ContactPrivacyResult
    func submitContactPrivacy(_ attempt: ContactPrivacyAttempt) async -> ContactPrivacyResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedGroupEditDriver: GroupEditDriver {
    let account: String
    let perform: (GroupEditAttempt) async -> GroupEditResult
    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedGroupCreationDriver: GroupCreationDriver {
    let account: String
    let perform: (GroupCreationAttempt) async -> GroupCreationResult
    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult { await perform(attempt) }
}

@MainActor
private struct MCPReviewedRecallDriver: RecallDriver {
    let account: String
    let perform: (RecallTarget, String) async -> RecallOutcome
    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome {
        await perform(target, confirmedThread)
    }
}

@MainActor
private struct MCPReviewedFriendDriver: FriendAcceptanceDriver {
    let account: String
    let perform: (FriendAcceptanceRecord, IncomingFriendEvent, FriendPrivacy) async -> FriendRequestOutcome
    func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                privacy: FriendPrivacy) async -> FriendRequestOutcome {
        await perform(record, request, privacy)
    }
}

@MainActor
private struct MCPReviewedRemovalDriver: ContactRemovalDriver {
    let account: String
    let perform: (ContactRemovalAttempt) async -> ContactRemovalResult
    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult { await perform(attempt) }
}
#endif
