import Foundation
import CryptoKit

enum DeliveryPhase: String, Codable, Equatable {
    case queued, submitting, simulated, accepted, rejected, notSubmitted, needsReview, cancelled

    var title: String {
        switch self {
        case .queued: AppLanguage.text("待提交")
        case .submitting: AppLanguage.text("正在提交")
        case .simulated: AppLanguage.text("已在本机演示")
        case .accepted: AppLanguage.text("服务端已接受")
        case .rejected: AppLanguage.text("服务端拒绝")
        case .notSubmitted: AppLanguage.text("未提交")
        case .needsReview: AppLanguage.text("结果待确认")
        case .cancelled: AppLanguage.text("已取消 · 未发送")
        }
    }

    var symbol: String {
        switch self {
        case .queued, .submitting: "clock"
        case .simulated: "iphone"
        case .accepted: "checkmark"
        case .cancelled: "xmark.circle"
        case .rejected, .notSubmitted, .needsReview: "exclamationmark.circle"
        }
    }
}

struct TextDelivery: Codable, Equatable {
    let operation: String
    let clientID: UInt32
    let createdAt: UInt32
    let account: String
    let recipient: String
    var phase: DeliveryPhase = .queued
    var serverID: String?
    var keywordForward: KeywordForwardSource?
    var keywordTestRevision: UUID? = nil
    // The journal job ID; a manual resend has its own per-confirmation batch.
    var scheduledSummary: UUID?
    var manualSummaryBatch: UUID?
    var mcpApproved: Bool?
    var mcpShareFingerprint: String?
    var mcpStickerDigest: String?
    var mcpFileFingerprint: String?
    var mcpPictureFingerprint: String?
    var mcpVideoFingerprint: String?
    var mcpVoicePart: MCPVoicePart?
    var manualVoicePart: ManualVoicePart?
    var forwardBatch: ForwardBatchStamp?
    var manualForwardFingerprint: String?
    var manualFileSHA256: String?
    var manualPictureFingerprint: String?
    var manualVideoFingerprint: String?
    var completedUploadPending: Bool?
    /// On the failed parent only; written atomically with the new attempt.
    var retryOperation: String?
    var requestDigest: String?

    /// Bind one operation to the exact, ordered request. Equal text in a
    /// second independently confirmed operation remains a legitimate send.
    func digest(body: String, quote: String?, mentions: [String], everyone: Bool) -> String {
        var hash = SHA256()
        for field in ["text-v1", account, recipient, operation, String(clientID), String(createdAt),
                      body, quote ?? "", everyone ? "1" : "0"] + mentions {
            let bytes = Data(field.utf8)
            withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func protocolID(for operation: String) -> UInt32 {
        let bytes = Array(operation.utf8)
        return bytes.withUnsafeBufferPointer { xm_text_client_id($0.baseAddress, $0.count) }
    }

    func validates(message: ChatMessage, in account: String) -> Bool {
        self.account == account && message.outgoing && message.id == "local-" + operation &&
            message.threadID == recipient && !recipient.isEmpty && recipient.utf8.count <= 256 &&
            recipient.trimmingCharacters(in: .whitespacesAndNewlines) == recipient &&
            recipient.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } &&
            !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !message.body.utf8.contains(0) && message.body.utf8.count <= ((forwardBatch != nil && forwardBatch?.card == nil && forwardBatch?.media == nil && forwardBatch?.combinedCard == false) ? MessageForwardReview.textLimit : 4096) &&
            clientID != 0 && Self.protocolID(for: operation) == clientID &&
            createdAt > 0 && message.timestamp == Double(createdAt) &&
            (phase == .accepted ? Self.validServerID(serverID) : serverID == nil) &&
            (phase != .cancelled || Self.canBeQueued(message)) &&
            (forwardBatch.map { $0.valid && manualForwardFingerprint != nil } ?? true) &&
            (manualForwardFingerprint.map { digest in
                AttachedFile.validDigest(digest) && validForwardBody(message) && !message.isSystemNotice &&
                    message.callHistory == nil && message.applicationMessage == nil && message.quoteKey == nil &&
                    message.mentionIDs == nil && message.localMentionEveryone == nil && retryOperation == nil &&
                    [.submitting, .accepted, .notSubmitted, .rejected, .needsReview].contains(phase) &&
                    hasPlainTextOrigin && keywordTestRevision == nil && manualFileSHA256 == nil &&
                    manualPictureFingerprint == nil && manualVideoFingerprint == nil && manualVoicePart == nil
            } ?? true) &&
            (retryOperation.map { next in
                (isDefinitivelyFailedUserText(message) || failedManualFileDigest(message) != nil ||
                    failedManualVoicePart(message) != nil || failedManualPictureFingerprint(message) != nil ||
                    failedManualVideoFingerprint(message) != nil) &&
                    next != operation && Self.protocolID(for: next) != 0
            } ?? true) &&
            (completedUploadPending.map { pending in
                pending && phase == .notSubmitted && isManualSend &&
                    message.attachedFile?.sourceSHA256 != nil
            } ?? true) &&
            (manualFileSHA256.map { digest in
                AttachedFile.validDigest(digest) && isManualSend && phase != .queued && phase != .cancelled &&
                    (message.attachedFile.map {
                        message.body == "文件" && $0.isValid && $0.protectedPacket == nil && $0.sourceSHA256 == nil &&
                            (1...UInt64(OutgoingFile.maxBytes)).contains($0.byteCount ?? 0)
                    } ?? (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (manualPictureFingerprint.map { digest in
                AttachedFile.validDigest(digest) && isManualSend && manualVoicePart == nil && manualFileSHA256 == nil &&
                    phase != .queued && phase != .cancelled &&
                    (Self.isLocalPictureSend(message) || (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (manualVideoFingerprint.map { digest in
                AttachedFile.validDigest(digest) && isManualSend && manualVoicePart == nil && manualFileSHA256 == nil &&
                    manualPictureFingerprint == nil && phase != .queued && phase != .cancelled &&
                    (Self.isLocalVideoSend(message) || (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (manualVoicePart.map { part in
                part.isValid && isManualSend && manualFileSHA256 == nil &&
                    phase != .queued && phase != .cancelled &&
                    message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedVoice.map { voice in
                        message.body == "语音" && voice.localPart == part.displayedPart &&
                            voice.protectedPacket == nil && (200...60_000).contains(voice.durationMS ?? 0)
                    } ?? (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (manualSummaryBatch == nil || scheduledSummary != nil) &&
            (mcpApproved.map { approved in
                approved && scheduledSummary == nil && keywordForward == nil && Self.canBeQueued(message) &&
                    phase != .queued && phase != .cancelled && phase != .simulated
            } ?? true) &&
            (mcpShareFingerprint.map { fingerprint in
                AttachedFile.validDigest(fingerprint) && mcpApproved == nil && mcpStickerDigest == nil && keywordForward == nil &&
                    scheduledSummary == nil && phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedLink?.reviewFingerprint == fingerprint ||
                     (phase == .accepted && message.attachedLink == nil && message.body == "消息已撤回"))
            } ?? true) &&
            (mcpFileFingerprint.map { fingerprint in
                AttachedFile.validDigest(fingerprint) && mcpApproved == nil && mcpShareFingerprint == nil &&
                    mcpStickerDigest == nil && keywordForward == nil && scheduledSummary == nil &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedFile.map { file in
                        message.body == "文件" && file.protectedPacket == nil && file.sourceSHA256 == nil &&
                            (file.byteCount ?? 0) > 0 && (file.byteCount ?? 0) <= UInt64(MCPFileIdentity.maximumBytes)
                    } ?? (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (mcpPictureFingerprint.map { fingerprint in
                AttachedFile.validDigest(fingerprint) && mcpApproved == nil && mcpShareFingerprint == nil &&
                    mcpStickerDigest == nil && mcpFileFingerprint == nil && keywordForward == nil && scheduledSummary == nil &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.localPicture == true && message.quoteServerID == nil && message.mentionIDs == nil &&
                    message.localMentionEveryone == nil &&
                    (message.body == "图片" || (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (mcpVideoFingerprint.map { fingerprint in
                AttachedFile.validDigest(fingerprint) && mcpApproved == nil && mcpShareFingerprint == nil &&
                    mcpStickerDigest == nil && mcpFileFingerprint == nil && mcpPictureFingerprint == nil &&
                    keywordForward == nil && scheduledSummary == nil &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedVideo.map { video in
                        message.body == "视频" && video.isValid && video.copies.isEmpty && video.protectedPacket == nil
                    } ?? (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (mcpVoicePart.map { part in
                part.isValid && (part.index != 1 || operation == part.batch.uuidString.lowercased()) &&
                    mcpApproved == nil && mcpShareFingerprint == nil && mcpStickerDigest == nil &&
                    mcpFileFingerprint == nil && mcpPictureFingerprint == nil && mcpVideoFingerprint == nil &&
                    keywordForward == nil && scheduledSummary == nil &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedVoice.map { voice in
                        message.body == "语音" && voice.localPart == part.displayedPart && voice.protectedPacket == nil &&
                            (200...60_000).contains(voice.durationMS ?? 0)
                    } ?? (phase == .accepted && message.body == "消息已撤回"))
            } ?? true) &&
            (mcpStickerDigest.map { digest in
                AttachedSticker.validDigest(digest) && mcpApproved == nil && mcpShareFingerprint == nil &&
                    keywordForward == nil && scheduledSummary == nil &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil &&
                    (message.attachedSticker == .init(digest: digest, protectedPacket: nil) ||
                     (phase == .accepted && message.attachedSticker == nil && message.body == "消息已撤回"))
            } ?? true) &&
            (scheduledSummary.map { _ in
                keywordForward == nil && Self.canBeQueued(message) &&
                    phase != .queued && phase != .cancelled && phase != .simulated &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil
            } ?? true) &&
            (keywordForward.map {
                phase != .queued && phase != .cancelled && phase != .simulated &&
                    $0.valid(recipient: recipient) && Self.canBeQueued(message) &&
                    message.quoteServerID == nil && message.mentionIDs == nil && message.localMentionEveryone == nil
            } ?? true) &&
            (keywordTestRevision.map { _ in
                hasPlainTextOrigin && [.submitting, .accepted, .rejected, .notSubmitted, .needsReview].contains(phase) &&
                    Self.canBeQueued(message) && message.quoteServerID == nil && message.mentionIDs == nil &&
                    message.localMentionEveryone == nil && !message.isSystemNotice && message.callHistory == nil &&
                    (message.body == KeywordForwardTest.body || (phase == .accepted && message.body == "消息已撤回"))
            } ?? true)
    }

    private func validForwardBody(_ row: ChatMessage) -> Bool {
        if forwardBatch?.combinedCard == true { return row.isLocalForwardPreview }
        if let media = forwardBatch?.media {
            guard !row.hasStaticCard, row.attachedForward == nil, row.attachedLink == nil, row.attachedImage == nil, row.attachedVoice == nil,
                  [row.localPicture == true,row.attachedVideo != nil,row.attachedFile != nil,row.attachedSticker != nil].filter({ $0 }).count == 1,
                  row.localPicture == true || row.originalPhotoSource == nil else { return false }
            switch media {
            case .photo: return Self.isLocalPictureSend(row) && row.originalPhotoSource?.isValid == true
            case .video: return Self.isLocalVideoSend(row) && row.attachedVideo?.originalSource?.isValid == true
            case .file: return row.body == "文件" && row.attachedFile.map { $0.isValid && $0.protectedPacket == nil && ($0.byteCount ?? 0) > 0 && PrivateMessageCodec.id(for: $0.name) == nil } == true
            case .sticker: return row.body == "表情" && row.attachedSticker.map { $0.isValid && $0.digest != nil && !$0.hasRenderableSource } == true
            }
        }
        switch forwardBatch?.card {
        case .rich: return row.forwardRich != nil && row.validRichCard
        case .record: return row.isLocalForwardPreview
        case .contact: return row.attachedContact?.forwardInfo != nil && row.validStaticCard && row.originalPhotoSource == nil
        case .location: return row.attachedLocation != nil && row.validStaticCard && row.originalPhotoSource == nil
        case .web: return row.body == "链接卡片" && row.attachedLink?.canSend == true && !row.hasStaticCard &&
            row.attachedImage == nil && row.attachedVideo == nil && row.attachedFile == nil && row.attachedVoice == nil &&
            row.attachedSticker == nil && row.attachedForward == nil && row.localPicture == nil && row.originalPhotoSource == nil
        case nil: return Self.canBeQueued(row)
        }
    }

    static func canBeQueued(_ row: ChatMessage) -> Bool {
        row.forwardRich == nil && row.localPicture == nil && row.originalPhotoSource == nil &&
            row.attachedImage == nil && row.attachedFile == nil && row.attachedVideo == nil &&
            row.attachedVoice == nil && row.attachedSticker == nil && row.attachedLink == nil &&
            row.attachedForward == nil && !row.hasStaticCard
    }

    func isDefinitivelyFailedUserText(_ row: ChatMessage) -> Bool {
        (phase == .notSubmitted || phase == .rejected) && Self.canBeQueued(row) &&
            !row.isSystemNotice && row.callHistory == nil && manualFileSHA256 == nil && manualVoicePart == nil &&
            manualPictureFingerprint == nil && manualVideoFingerprint == nil && isManualSend
    }

    private var isManualSend: Bool { manualForwardFingerprint == nil && keywordTestRevision == nil && hasPlainTextOrigin }

    private var hasPlainTextOrigin: Bool {
        keywordForward == nil && scheduledSummary == nil && mcpApproved == nil && mcpShareFingerprint == nil &&
            mcpStickerDigest == nil && mcpFileFingerprint == nil && mcpPictureFingerprint == nil &&
            mcpVideoFingerprint == nil && mcpVoicePart == nil
    }

    func failedManualFileDigest(_ row: ChatMessage) -> String? {
        guard (phase == .notSubmitted || phase == .rejected), isManualSend,
              let file = row.attachedFile, file.isValid, file.protectedPacket == nil,
              let digest = file.sourceSHA256 ?? manualFileSHA256, AttachedFile.validDigest(digest) else { return nil }
        return digest
    }

    private static func isLocalPictureSend(_ row: ChatMessage) -> Bool {
        row.body == "图片" && row.localPicture == true && !row.isSystemNotice && row.callHistory == nil &&
            (row.originalPhotoSource?.isValid ?? true) && row.attachedImage == nil && row.attachedFile == nil &&
            row.attachedVideo == nil && row.attachedVoice == nil && row.attachedSticker == nil &&
            row.attachedLink == nil && row.attachedForward == nil && !row.hasStaticCard &&
            row.mentionIDs == nil && row.localMentionEveryone == nil
    }

    func failedManualPictureFingerprint(_ row: ChatMessage) -> String? {
        guard (phase == .notSubmitted || phase == .rejected), isManualSend, Self.isLocalPictureSend(row),
              let digest = manualPictureFingerprint, AttachedFile.validDigest(digest) else { return nil }
        return digest
    }

    private static func isLocalVideoSend(_ row: ChatMessage) -> Bool {
        guard let video = row.attachedVideo, video.isValid, video.copies.isEmpty, video.protectedPacket == nil,
              let seconds = video.seconds, (1...OutgoingVideo.maxSeconds).contains(seconds) else { return false }
        return row.body == "视频" && row.localPicture == nil && row.originalPhotoSource == nil &&
            !row.isSystemNotice && row.callHistory == nil && row.attachedImage == nil && row.attachedFile == nil &&
            row.attachedVoice == nil && row.attachedSticker == nil && row.attachedLink == nil &&
            row.attachedForward == nil && !row.hasStaticCard &&
            row.mentionIDs == nil && row.localMentionEveryone == nil
    }

    func failedManualVideoFingerprint(_ row: ChatMessage) -> String? {
        guard (phase == .notSubmitted || phase == .rejected), isManualSend, Self.isLocalVideoSend(row),
              let digest = manualVideoFingerprint, AttachedFile.validDigest(digest) else { return nil }
        return digest
    }

    func failedManualVoicePart(_ row: ChatMessage) -> ManualVoicePart? {
        guard (phase == .notSubmitted || phase == .rejected), isManualSend, let part = manualVoicePart,
              part.isValid, let voice = row.attachedVoice, voice.isValid, voice.localPart == part.displayedPart,
              voice.protectedPacket == nil else { return nil }
        return part
    }

    static func validServerID(_ id: String?) -> Bool {
        guard let id, let n = UInt64(id), n > 0 else { return false }
        return String(n) == id
    }

    mutating func finish(_ outcome: TextSubmissionOutcome) {
        precondition(phase == .submitting)
        switch outcome {
        case .simulated: phase = .simulated
        case .accepted(let id):
            if Self.validServerID(id) {
                serverID = id
                phase = .accepted
            } else {
                phase = .needsReview
            }
        case .rejected: phase = .rejected
        case .notSubmitted: phase = .notSubmitted
        case .completedFileUpload: phase = .notSubmitted; completedUploadPending = true
        case .needsReview, .acceptedHistory: phase = .needsReview
        }
    }
}

struct ForegroundReplyReview: Identifiable, Equatable {
    let id: UUID
    let account: String
    let source: MessageKey
    let deadline: ContinuousClock.Instant
    var operation: String { id.uuidString.lowercased() }

    static func body(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...4096).contains(value.utf8.count), !value.utf8.contains(0) else { return nil }
        return value
    }
}

@MainActor
struct ForegroundReplyDriver: TextSubmissionDriver {
    let account: String
    let send: (TextSubmission) async -> TextSubmissionOutcome
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { await send(intent) }
}

struct KeywordForwardSource: Codable, Equatable {
    let key: MessageKey
    let revision: UUID
    var matched: String? = nil

    func valid(recipient: String) -> Bool {
        key.threadID.caseInsensitiveCompare(recipient) != .orderedSame && DirectoryCache.validID(key.threadID) &&
            TextDelivery.validServerID(key.serverOrLocalID) && (matched.map(KeywordForwardRule.validMatchReason) ?? true)
    }
}

struct KeywordForwardRule: Codable, Equatable {
    static let prefix = "[小而美关键词转发]"
    static let maxTargets = 4
    static let maxSources = 30
    let revision: UUID
    let enabledAt: Date?
    let forwardAll: Bool
    let words: [String]
    let sources: [String]
    let targets: [String]
    var webhookURL: String?
    var webhookApproval: String? = nil

    static func words(in raw: String) -> [String]? {
        guard raw.utf8.count <= 2048 else { return nil }
        let splits = CharacterSet(charactersIn: ",，;；|\n\r")
        var known = Set<String>()
        let words = raw.components(separatedBy: splits).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty && known.insert($0.lowercased()).inserted }
        return words.count <= 24 && words.allSatisfy(Self.validWord) ? words : nil
    }

    private static func validWord(_ word: String) -> Bool {
        (1...96).contains(word.utf8.count) && DirectoryCache.validLabel(word) &&
            word == word.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func valid(account: String) -> Bool {
        func validIdentities(_ ids: [String], count: Int) -> Bool {
            ids.count <= count && Set(ids.map { $0.lowercased() }).count == ids.count &&
                ids.allSatisfy {
                    DirectoryCache.validID($0) && DirectoryCache.validLabel($0) &&
                        $0.utf8.count <= 256 && $0.lowercased() != account.lowercased()
                }
        }
        return validIdentities(sources, count: Self.maxSources) && validIdentities(targets, count: Self.maxTargets) &&
            words.count <= 24 && Set(words.map { $0.lowercased() }).count == words.count && words.allSatisfy(Self.validWord) &&
            (webhookURL.map(KeywordWebhookTarget.valid) ?? true) &&
            (webhookApproval.map { webhookURL != nil && $0.utf8.count == 32 &&
                $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } ?? true) &&
            (enabledAt.map { $0.timeIntervalSince1970.isFinite && (!targets.isEmpty || webhookURL != nil) &&
                (forwardAll || !sources.isEmpty || !words.isEmpty) } ?? true)
    }

    static func validMatchReason(_ reason: String) -> Bool {
        (1...265).contains(reason.utf8.count) && DirectoryCache.validLabel(reason)
    }

    func permitsWebhook(_ url: String, approvedURLs: [String], approval: String?) -> Bool {
        webhookURL == url && approvedURLs.contains(url) && webhookApproval == approval
    }

    func activated(at date: Date) -> Self {
        .init(revision: revision, enabledAt: date, forwardAll: forwardAll, words: words, sources: sources,
              targets: targets, webhookURL: webhookURL, webhookApproval: webhookApproval)
    }

    func matches(_ row: ChatMessage, text: String, liveSince: Date, now: Date) -> Bool {
        matchReason(row, text: text, liveSince: liveSince, now: now) != nil
    }

    func matchReason(_ row: ChatMessage, text: String, liveSince: Date, now: Date) -> String? {
        guard let enabledAt, !row.isLocal, !row.isSystemNotice, row.callHistory == nil, !row.outgoing, TextDelivery.validServerID(row.id),
              row.date >= max(enabledAt, liveSince.addingTimeInterval(-2), now.addingTimeInterval(-120)),
              row.date <= now.addingTimeInterval(10),
              !text.contains(Self.prefix), !text.contains("[关键词推送 |"),
              !text.contains("[关键词推送测试]") else { return nil }
        if forwardAll { return "forward_all" }
        if sources.contains(row.threadID) {
            return (ConversationCategory.peerFamily(row.threadID) == 2 ? "chatroom:" : "contact:") + row.threadID
        }
        return words.first { text.range(of: $0, options: [.caseInsensitive]) != nil }
    }
}

enum KeywordWebhookTarget {
    static func valid(_ raw: String) -> Bool {
        guard (12...512).contains(raw.utf8.count), raw.hasPrefix("https://"),
              raw.utf8.allSatisfy({ (33...126).contains($0) }), !raw.contains("\\"),
              let parts = URLComponents(string: raw), parts.url?.absoluteString == raw,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil,
              parts.fragment == nil, parts.percentEncodedPath.count > 1,
              let host = parts.host, host == host.lowercased(), host.contains("."),
              host.utf8.contains(where: { (97...122).contains($0) }) else { return false }
        return true
    }
}

enum KeywordWebhookPhase: String, Codable {
    case submitting, accepted, rejected, notSubmitted, needsReview

    var title: String {
        switch self {
        case .submitting: AppLanguage.text("正在提交")
        case .accepted: AppLanguage.text("接收端已接受")
        case .rejected: AppLanguage.text("接收端拒绝")
        case .notSubmitted: AppLanguage.text("未提交")
        case .needsReview: AppLanguage.text("结果待确认")
        }
    }
}

struct KeywordWebhookReceipt: Codable, Equatable, Identifiable {
    let id: UUID
    let source: MessageKey
    let url: String
    let created: Date
    var phase: KeywordWebhookPhase
    var matched: String? = nil

    func valid(account: String) -> Bool {
        DirectoryCache.validID(source.threadID) && source.threadID.utf8.count <= 256 &&
            source.threadID.caseInsensitiveCompare(account) != .orderedSame &&
            TextDelivery.validServerID(source.serverOrLocalID) && KeywordWebhookTarget.valid(url) &&
            created.timeIntervalSince1970.isFinite && created.timeIntervalSince1970 > 0 &&
            (matched.map(KeywordForwardRule.validMatchReason) ?? true)
    }
}

struct KeywordDeliveryRecord: Identifiable {
    enum Channel: String, CaseIterable, Identifiable {
        case wechat, webhook
        var id: Self { self }
        var title: String { self == .wechat ? AppLanguage.text("微信") : "Webhook" }
        var icon: String { self == .wechat ? "bubble.left" : "network" }
    }

    enum State: String, CaseIterable, Identifiable {
        case submitting, accepted, rejected, notSubmitted, needsReview
        var id: Self { self }
        var title: String {
            switch self {
            case .submitting: AppLanguage.text("正在提交")
            case .accepted: AppLanguage.text("接收端已接受")
            case .rejected: AppLanguage.text("接收端拒绝")
            case .notSubmitted: AppLanguage.text("未提交")
            case .needsReview: AppLanguage.text("结果待确认")
            }
        }
    }

    enum Key: Hashable {
        case wechat(MessageKey)
        case webhook(UUID)
    }

    let id: Key
    let channel: Channel
    let state: State
    let attemptedAt: Date
    let origin: MessageKey?
    let target: String
    let isTest: Bool
    let matched: String?

    var sortKey: String {
        switch id {
        case .wechat(let key): "wechat:" + key.threadID + ":" + key.serverOrLocalID
        case .webhook(let token): "webhook:" + token.uuidString
        }
    }
}

struct KeywordForwardTest: Identifiable, Equatable {
    static let body = KeywordForwardRule.prefix + "\n通道测试：这是一条手动确认的测试消息，不含聊天摘要。"
    let id: UUID
    let account: String
    let recipient: String
    let revision: UUID
    let reviewedAt: Date

    var operation: String { id.uuidString.lowercased() }
}

struct KeywordForwardCandidate {
    let source: KeywordForwardSource
    let recipient: String
    let liveSince: Date
}

@MainActor
struct KeywordForwardDriver: TextSubmissionDriver {
    let account: String
    let action: (TextSubmission) async -> TextSubmissionOutcome
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome { await action(intent) }
}

struct QueuedTextCancellation: Equatable {
    let key: MessageKey
    let delivery: TextDelivery
}

struct FailedTextRetry: Equatable, Identifiable {
    var id: MessageKey { key }
    let key: MessageKey
    let original: TextDelivery
    let body: String
    let context: ReviewedTextContext
}

enum FailedSendRetryResult: Equatable {
    case attempt(MessageKey, DeliveryPhase)
    case noLongerEligible, noCapacity, storageUnavailable

    var message: String? {
        switch self {
        case .attempt: nil
        case .noLongerEligible: AppLanguage.text("原任务、收件人、引用或提及已变化，没有发起重试。")
        case .noCapacity: AppLanguage.text("本机发送队列或存储已达上限，没有发起重试。")
        case .storageUnavailable: AppLanguage.text("本机无法保存新任务，没有发起重试。")
        }
    }
}

enum QueuedTextCancellationResult: Equatable {
    case cancelled, noLongerQueued, storageUnavailable

    var failureMessage: String? {
        switch self {
        case .cancelled: nil
        case .noLongerQueued: AppLanguage.text("这条任务已不在待提交状态；没有取消。请查看当前发送状态。")
        case .storageUnavailable: AppLanguage.text("本机未能保存取消记录；这条任务没有被取消。")
        }
    }
}

struct QuoteOriginal: Equatable {
    let key: MessageKey
    let body: String
    let sentAt: UInt32
    let outgoing: Bool
    var groupSenderID: String? = nil
    var messageType: UInt32 = 1
    var partialText: String? = nil
}

/// A phone review binds the original, exact roster identities and names.
/// Never rebuild an approved mention prefix from a changed roster.
struct ReviewedTextContext: Equatable {
    struct Member: Equatable {
        let id: String
        let displayName: String
    }

    var quote: QuoteOriginal? = nil
    var members: [Member] = []
    var everyone = false

    var ids: [String] { members.map(\.id) }

    func render(_ body: String) -> String {
        let prefix = everyone ? MentionScope.everyonePrefix :
            members.map { "@" + $0.displayName + "\u{2005}" }.joined()
        return prefix + body
    }

    func matches(_ row: ChatMessage, body: String) -> Bool {
        row.body == render(body) && row.quoteServerID == quote?.key.serverOrLocalID &&
            (row.mentionIDs ?? []) == ids && (row.localMentionEveryone == true) == everyone
    }
}

struct TextSubmission {
    let delivery: TextDelivery
    let body: String
    let confirmedRecipient: String
    var quote: QuoteOriginal? = nil
    var mentions: [String] = []
    var mentionEveryone = false

    var matchesRequest: Bool {
        guard let digest = delivery.requestDigest else { return true } // legacy and separately reviewed handoffs
        return delivery.recipient == confirmedRecipient && delivery.phase == .submitting &&
            digest == delivery.digest(body: body, quote: quote?.key.serverOrLocalID,
                                      mentions: mentions, everyone: mentionEveryone)
    }
}

enum MentionScope {
    static let everyonePrefix = "@all\u{2005}"

    static func validID(_ id: String) -> Bool {
        let family = ConversationCategory.peerFamily(id)
        return family != 0 && family != 2 && id.utf8.count <= 256 && id != "notify@all" &&
            id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                    [45, 46, 64, 95].contains($0)
            }
    }

    // Use only a shared group display name, never a private contact remark.
    static func displayName(_ member: GroupMember) -> String {
        let name = member.displayName
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            name.contains("\u{2005}") || name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            ? member.id : name
    }
}

enum TextSubmissionOutcome: Equatable {
    case acceptedHistory(String, String)
    case simulated, accepted(String), rejected, notSubmitted, needsReview, completedFileUpload
}

@MainActor
protocol TextSubmissionDriver {
    var account: String { get }
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome
}

@MainActor
struct FixtureTextDriver: TextSubmissionDriver {
    let account = "demo_self"

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, !intent.mentionEveryone, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        // An offline receipt is deliberately not a server acknowledgement.
        return .simulated
    }
}

struct RecallTarget: Equatable {
    let key: MessageKey
    let source: TextDelivery
    var isFile: Bool = false
}

enum RecallPhase: String, Codable, Equatable {
    case submitting, rejected, notSubmitted, needsReview

    var title: String {
        switch self {
        case .submitting: "正在撤回"
        case .rejected: "微信未接受撤回"
        case .notSubmitted: "撤回未提交"
        case .needsReview: "撤回结果待确认"
        }
    }
}

struct RecallAttempt: Codable, Equatable {
    let key: MessageKey
    let sourceOperation: String
    var phase: RecallPhase
}

enum RecallOutcome: Equatable {
    case accepted, rejected, notSubmitted, needsReview
}

@MainActor
protocol RecallDriver {
    var account: String { get }
    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome
}

struct MusicCardPayload: Codable, Equatable, Sendable {
    var subtype: UInt32
    var singer: String? = nil
    var album: String? = nil
    var coverURL: String? = nil
    var dataURL: String? = nil
    var lowDataURL: String? = nil
    var lowURL: String? = nil
    var appID: String? = nil
    var appName: String? = nil
    var mid: String? = nil
    var durationMS: UInt32? = nil
    var genre: String? = nil
    var issueDate: String? = nil
    var identification: String? = nil
    var extInfo: String? = nil
    var lyric: String? = nil
    var mvObjectID: String? = nil
    var mvNonceID: String? = nil
    var mvMakerNickname: String? = nil
    var mvOperationURL: String? = nil
    var rawXML: String? = nil

    var playableURL: URL? {
        dataURL.flatMap(LinkCard.webAddress) ?? lowDataURL.flatMap(LinkCard.webAddress)
    }

    var coverImageURL: URL? {
        coverURL.flatMap(LinkCard.webAddress)
    }

    var displaySource: String? {
        appName
    }

    var isValid: Bool {
        (subtype == 3 || subtype == 76) &&
        (singer.map { LinkCard.safeText($0, max: 1024) } ?? true) &&
        (album.map { LinkCard.safeText($0, max: 1024) } ?? true) &&
        (coverURL.map { LinkCard.webAddress($0) != nil } ?? true) &&
        (dataURL.map { LinkCard.webAddress($0) != nil } ?? true) &&
        (lowDataURL.map { LinkCard.webAddress($0) != nil } ?? true) &&
        (lowURL.map { LinkCard.webAddress($0) != nil } ?? true) &&
        (appID.map {
            !$0.isEmpty && $0.utf8.count <= 64 && $0.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 == 45
            }
        } ?? true) &&
        (appName.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (mid.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (durationMS.map { $0 > 0 } ?? true) &&
        (genre.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (issueDate.map { LinkCard.safeText($0, max: 128) } ?? true) &&
        (identification.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (extInfo.map { LinkCard.safeText($0, max: 2048) } ?? true) &&
        (lyric.map { LinkCard.safeText($0, max: 8192) } ?? true) &&
        (mvObjectID.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (mvNonceID.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (mvMakerNickname.map { LinkCard.safeText($0, max: 256) } ?? true) &&
        (mvOperationURL.map { LinkCard.webAddress($0) != nil } ?? true) &&
        (rawXML.map { $0.utf8.count <= 32_768 && !$0.unicodeScalars.contains(where: { $0.value == 0 }) } ?? true)
    }

    func parameterRows(card: LinkCard) -> [(label: String, value: String)] {
        var rows: [(String, String)] = [
            ("协议类型 (type)", "\(subtype)"),
        ]
        if let v = card.title, !v.isEmpty { rows.append(("歌曲名 (title)", v)) }
        if let v = singer ?? card.summary, !v.isEmpty { rows.append(("歌手 (des / mvSingerName)", v)) }
        if let v = album, !v.isEmpty { rows.append(("专辑 (mvAlbumName)", v)) }
        if let v = appName ?? card.source, !v.isEmpty { rows.append(("来源应用 (appname)", v)) }
        if let v = appID, !v.isEmpty { rows.append(("来源 AppID (appid)", v)) }
        if let v = card.url, !v.isEmpty { rows.append(("网页链接 (url)", v)) }
        if let v = dataURL, !v.isEmpty { rows.append(("音频直链 (dataurl)", v)) }
        if let v = lowDataURL, !v.isEmpty { rows.append(("低码率音频 (lowdataurl)", v)) }
        if let v = lowURL, !v.isEmpty { rows.append(("低带宽网页 (lowurl)", v)) }
        if let v = coverURL, !v.isEmpty { rows.append(("封面链接 (songalbumurl / mvCoverUrl)", v)) }
        if let v = mid, !v.isEmpty { rows.append(("歌曲 MID (mid)", v)) }
        if let ms = durationMS, ms > 0 { rows.append(("时长 (musicDuration)", "\(ms) ms (\(ms / 1000)s)")) }
        if let v = genre, !v.isEmpty { rows.append(("流派 (mvMusicGenre)", v)) }
        if let v = issueDate, !v.isEmpty { rows.append(("发行日期 (mvIssueDate)", v)) }
        if let v = identification, !v.isEmpty { rows.append(("歌曲标识 (mvIdentification)", v)) }
        if let v = extInfo, !v.isEmpty { rows.append(("扩展信息 (mvExtInfo)", v)) }
        if let v = lyric, !v.isEmpty { rows.append(("歌词 (songlyric)", v)) }
        if let v = mvObjectID, !v.isEmpty { rows.append(("MV ObjectId", v)) }
        if let v = mvNonceID, !v.isEmpty { rows.append(("MV NonceId", v)) }
        if let v = mvMakerNickname, !v.isEmpty { rows.append(("MV 作者昵称", v)) }
        if let v = mvOperationURL, !v.isEmpty { rows.append(("MV 运营链接", v)) }
        return rows
    }

    func formattedRawContent(card: LinkCard) -> String {
        if let rawXML, !rawXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return rawXML
        }
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        var lines: [String] = []
        lines.append("<appmsg appid=\"\(esc(appID ?? ""))\" sdkver=\"0\">")
        lines.append("  <title>\(esc(card.title ?? ""))</title>")
        lines.append("  <des>\(esc(singer ?? card.summary ?? ""))</des>")
        lines.append("  <type>\(subtype)</type>")
        lines.append("  <url>\(esc(card.url ?? ""))</url>")
        if let lowURL { lines.append("  <lowurl>\(esc(lowURL))</lowurl>") }
        if let dataURL { lines.append("  <dataurl>\(esc(dataURL))</dataurl>") }
        if let lowDataURL { lines.append("  <lowdataurl>\(esc(lowDataURL))</lowdataurl>") }
        if let coverURL { lines.append("  <songalbumurl>\(esc(coverURL))</songalbumurl>") }
        if let lyric { lines.append("  <songlyric>\(esc(lyric))</songlyric>") }
        if let appName { lines.append("  <sourcedisplayname>\(esc(appName))</sourcedisplayname>") }
        lines.append("  <musicShareItem>")
        if let mid { lines.append("    <mid>\(esc(mid))</mid>") }
        if let singer { lines.append("    <mvSingerName>\(esc(singer))</mvSingerName>") }
        if let album { lines.append("    <mvAlbumName>\(esc(album))</mvAlbumName>") }
        if let durationMS { lines.append("    <musicDuration>\(durationMS)</musicDuration>") }
        if let coverURL { lines.append("    <mvCoverUrl>\(esc(coverURL))</mvCoverUrl>") }
        if let mvObjectID { lines.append("    <mvObjectId>\(esc(mvObjectID))</mvObjectId>") }
        if let mvNonceID { lines.append("    <mvNonceId>\(esc(mvNonceID))</mvNonceId>") }
        lines.append("  </musicShareItem>")
        lines.append("</appmsg>")
        if let appName {
            lines.append("<appinfo><version>1</version><appname>\(esc(appName))</appname></appinfo>")
        }
        return lines.joined(separator: "\n")
    }
}

struct TemplateKVLine: Codable, Equatable, Sendable {
    let key: String?
    let value: String
    var color: String? = nil
}

struct TemplateActionItem: Codable, Equatable, Sendable, Identifiable {
    var id: String { "\(word)|\(url ?? "")|\(weappUsername ?? "")|\(weappPath ?? "")|\(tingCategoryId ?? "")" }
    let word: String
    var url: String? = nil
    var hintWord: String? = nil
    var weappUsername: String? = nil
    var weappPath: String? = nil
    var weappAppID: String? = nil
    var tingCategoryId: String? = nil
    var tingTitle: String? = nil
}

struct TemplateCardPayload: Codable, Equatable, Sendable {
    var iconUrl: String? = nil
    var displayName: String? = nil
    var displayNameDesc: String? = nil
    var pubTime: UInt64? = nil
    var firstData: String? = nil
    var toplineKey: String? = nil
    var toplineValue: String? = nil
    var toplineColor: String? = nil
    var toplineStrike: Bool? = nil
    var lines: [TemplateKVLine] = []
    var middleTip: String? = nil
    var footerText: String? = nil
    var actions: [TemplateActionItem] = []

    var isMeaningful: Bool {
        displayName != nil || firstData != nil || toplineValue != nil || !lines.isEmpty || middleTip != nil || footerText != nil || !actions.isEmpty
    }
}

struct ReaderArticlePayload: Codable, Equatable, Sendable, Identifiable {
    var id: String { "\(title)|\(url ?? "")|\(pubTime ?? 0)" }
    let title: String
    var digest: String? = nil
    var url: String? = nil
    var coverUrl: String? = nil
    var pubTime: UInt64? = nil
}

struct LinkCard: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case link, music, video, channels, notice

        var title: String {
            switch self {
            case .link: "链接"
            case .music: "音乐分享"
            case .video: "视频链接"
            case .channels: "视频号"
            case .notice: "服务推送"
            }
        }

        var symbol: String {
            switch self {
            case .link: "link"
            case .music: "music.note"
            case .video, .channels: "play.rectangle"
            case .notice: "bell.badge"
            }
        }
    }
    let kind: Kind
    let title: String?
    let summary: String?
    let url: String?
    let source: String?
    let durationSeconds: UInt32?
    var thumbnailURL: String? = nil
    var channelsPacket: Data? = nil
    var hasChannelsCover: Bool? = nil
    var channelsCoverPacket: Data? = nil
    var music: MusicCardPayload? = nil
    var templateCard: TemplateCardPayload? = nil
    var readerArticles: [ReaderArticlePayload]? = nil

    var coverEvidence: Data? {
        guard kind == .channels, hasChannelsCover != false else { return nil }
        return channelsPacket ?? channelsCoverPacket
    }

    var headline: String { title ?? source ?? kind.title }
    var destination: URL? { url.flatMap(Self.webAddress) }
    var destinationLabel: String? {
        guard let address = destination, let host = address.host(percentEncoded: true) else { return nil }
        let port = address.port.map { ":\($0)" } ?? ""
        return (address.scheme?.lowercased() == "http" ? "http://" : "") + host + port
    }

    var isValid: Bool {
        (title != nil || summary != nil || url != nil || source != nil || channelsPacket != nil || hasChannelsCover == true || music != nil || templateCard?.isMeaningful == true || (readerArticles?.isEmpty == false)) &&
        (title.map { Self.safeText($0, max: 16_384) } ?? true) &&
        (summary.map { Self.safeText($0, max: 16_384) } ?? true) &&
        (source.map { Self.safeText($0, max: 1024) } ?? true) &&
        (url.map { Self.webAddress($0) != nil } ?? true) &&
        (thumbnailURL.map { Self.thumbnail($0) != nil } ?? true) &&
        (kind == .channels ? (url == nil && thumbnailURL == nil) : durationSeconds == nil) &&
        (durationSeconds.map { $0 > 0 } ?? true) &&
        (channelsPacket.map { kind == .channels && !$0.isEmpty && $0.count <= 24 * 1024 } ?? true) &&
        (hasChannelsCover == nil || kind == .channels) &&
        (channelsCoverPacket.map { kind == .channels && hasChannelsCover == true && channelsPacket == nil &&
            !$0.isEmpty && $0.count <= 24 * 1024 } ?? true) &&
        (music.map { kind == .music && $0.isValid } ?? true)
    }

    /// Allow a newer projection of the same original, not changed card text
    /// or a different protected source for an already committed identity.
    func mergingChannelsEvidence(from other: Self) -> Self? {
        guard kind == .channels, other.kind == .channels else { return nil }
        func base(_ card: Self) -> Self {
            var clean = card
            clean.channelsPacket = nil; clean.channelsCoverPacket = nil; clean.hasChannelsCover = nil
            return clean
        }
        let old = channelsPacket ?? channelsCoverPacket
        let fresh = other.channelsPacket ?? other.channelsCoverPacket
        guard base(self) == base(other), old == nil || fresh == nil || old == fresh,
              hasChannelsCover == nil || other.hasChannelsCover == nil || hasChannelsCover == other.hasChannelsCover
        else { return nil }
        var merged = self
        merged.channelsPacket = channelsPacket ?? other.channelsPacket
        merged.channelsCoverPacket = merged.channelsPacket == nil ? channelsCoverPacket ?? other.channelsCoverPacket : nil
        merged.hasChannelsCover = hasChannelsCover ?? other.hasChannelsCover
        return merged.isValid ? merged : nil
    }

    var canSend: Bool {
        guard isValid else { return false }
        if kind == .music {
            return music != nil && thumbnailURL == nil && durationSeconds == nil &&
                title.map { Self.safeText($0, max: 1024) } == true &&
                summary.map { Self.safeText($0, max: 1024) } != false &&
                destination != nil
        }
        return kind == .link && source == nil && durationSeconds == nil &&
            title.map { Self.safeText($0, max: 1024) } == true &&
            summary.map { Self.safeText($0, max: 4096) } != false && destination != nil
    }

    /// Kept with a reviewed operation even if the card itself is recalled.
    /// Covers the optional thumbnail and description, not just its address.
    var reviewFingerprint: String? {
        guard canSend else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map(ForwardedRecord.hash)
    }

    func sameSentCard(as other: LinkCard) -> Bool {
        if kind == .music && other.kind == .music {
            return title == other.title && (
                destination?.absoluteString == other.destination?.absoluteString ||
                (music?.dataURL != nil && music?.dataURL == other.music?.dataURL)
            )
        }
        return kind == other.kind && title == other.title && summary == other.summary &&
            destination?.absoluteString == other.destination?.absoluteString
    }

    func matches(_ query: String) -> Bool {
        if [title, summary, url, source, music?.singer, music?.album, music?.appName,
            templateCard?.displayName, templateCard?.firstData, templateCard?.toplineValue,
            templateCard?.middleTip, templateCard?.footerText]
            .compactMap({ $0 })
            .contains(where: { $0.localizedStandardContains(query) }) {
            return true
        }
        if let lines = templateCard?.lines,
           lines.contains(where: { ($0.key?.localizedStandardContains(query) ?? false) || $0.value.localizedStandardContains(query) }) {
            return true
        }
        if let articles = readerArticles,
           articles.contains(where: { $0.title.localizedStandardContains(query) || ($0.digest?.localizedStandardContains(query) ?? false) }) {
            return true
        }
        return false
    }

    static func draft(title: String, address: String, summary: String, thumb: String) -> LinkCard? {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let thumb = thumb.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let canonical = webAddress(raw), thumb.isEmpty || Self.thumbnail(thumb) != nil else { return nil }
        let card = LinkCard(kind: .link, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            summary: caption.isEmpty ? nil : caption, url: canonical.absoluteString,
                            source: nil, durationSeconds: nil, thumbnailURL: Self.thumbnail(thumb)?.absoluteString)
        return card.canSend ? card : nil
    }

    static func musicDraft(
        subtype: UInt32 = 3,
        title: String,
        address: String,
        singer: String = "",
        album: String = "",
        coverURL: String = "",
        dataURL: String = "",
        lowDataURL: String = "",
        lowURL: String = "",
        appID: String = "",
        appName: String = "",
        mid: String = "",
        durationMS: UInt32? = nil,
        genre: String = "",
        issueDate: String = "",
        identification: String = "",
        extInfo: String = "",
        lyric: String = "",
        mvObjectID: String = "",
        mvNonceID: String = "",
        mvMakerNickname: String = "",
        mvOperationURL: String = ""
    ) -> LinkCard? {
        func clean(_ s: String) -> String? {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func cleanURL(_ s: String) -> String? {
            guard let raw = clean(s) else { return nil }
            return webAddress(raw)?.absoluteString
        }
        guard subtype == 3 || subtype == 76,
              let cleanTitle = clean(title),
              let canonicalURL = cleanURL(address) else { return nil }
        if clean(coverURL) != nil && cleanURL(coverURL) == nil { return nil }
        if clean(dataURL) != nil && cleanURL(dataURL) == nil { return nil }
        if clean(lowDataURL) != nil && cleanURL(lowDataURL) == nil { return nil }
        if clean(lowURL) != nil && cleanURL(lowURL) == nil { return nil }
        if clean(mvOperationURL) != nil && cleanURL(mvOperationURL) == nil { return nil }
        let cleanSinger = clean(singer)
        let cleanAppName = clean(appName)
        let payload = MusicCardPayload(
            subtype: subtype,
            singer: cleanSinger,
            album: clean(album),
            coverURL: cleanURL(coverURL),
            dataURL: cleanURL(dataURL),
            lowDataURL: cleanURL(lowDataURL),
            lowURL: cleanURL(lowURL),
            appID: clean(appID),
            appName: cleanAppName,
            mid: clean(mid),
            durationMS: durationMS.flatMap { $0 > 0 ? $0 : nil },
            genre: clean(genre),
            issueDate: clean(issueDate),
            identification: clean(identification),
            extInfo: clean(extInfo),
            lyric: clean(lyric),
            mvObjectID: clean(mvObjectID),
            mvNonceID: clean(mvNonceID),
            mvMakerNickname: clean(mvMakerNickname),
            mvOperationURL: cleanURL(mvOperationURL)
        )
        let card = LinkCard(
            kind: .music,
            title: cleanTitle,
            summary: cleanSinger,
            url: canonicalURL,
            source: cleanAppName,
            durationSeconds: nil,
            music: payload
        )
        return card.canSend ? card : nil
    }

    static func safeText(_ value: String, max: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.utf8.count <= max && !value.unicodeScalars.contains { scalar in
            (scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t" && scalar != "\r") ||
                [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
                (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }

    static func webAddress(_ value: String) -> URL? {
        guard (1...8192).contains(value.utf8.count), !value.contains("\\"),
              !value.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              let split = value.range(of: "://"),
              let authority = value[split.upperBound...].split(maxSplits: 1,
                    omittingEmptySubsequences: false, whereSeparator: { "/?#".contains($0) }).first,
              !authority.isEmpty, !authority.contains("@"), !authority.contains("%") else { return nil }
        let componentsStorage: URLComponents
        if let direct = URLComponents(string: value) {
            componentsStorage = direct
        } else {
            let authEnd = authority.endIndex
            let prefix = value[..<authEnd]
            let tail = value[authEnd...]
            var escapedTail = ""
            escapedTail.reserveCapacity(tail.count + 16)
            for scalar in tail.unicodeScalars {
                switch scalar {
                case "|": escapedTail += "%7C"
                case "^": escapedTail += "%5E"
                case "[": escapedTail += "%5B"
                case "]": escapedTail += "%5D"
                case "{": escapedTail += "%7B"
                case "}": escapedTail += "%7D"
                case "`": escapedTail += "%60"
                case "\"": escapedTail += "%22"
                case "<": escapedTail += "%3C"
                case ">": escapedTail += "%3E"
                default: escapedTail.unicodeScalars.append(scalar)
                }
            }
            guard let retried = URLComponents(string: String(prefix) + escapedTail) else { return nil }
            componentsStorage = retried
        }
        var components = componentsStorage
        guard let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        components.scheme = scheme
        components.host = host.lowercased()
        if components.port == (scheme == "https" ? 443 : 80) { components.port = nil }
        if components.percentEncodedPath.isEmpty { components.percentEncodedPath = "/" }
        guard let url = components.url, url.absoluteString.utf8.count <= 8192 else { return nil }
        return url
    }

    private static func thumbnail(_ value: String) -> URL? {
        guard let url = webAddress(value) else { return nil }
        let bytes = Array(url.absoluteString.utf8)
        let valid = bytes.withUnsafeBufferPointer { xm_share_thumbnail_valid($0.baseAddress, $0.count) == 1 }
        return valid ? url : nil
    }
}

struct LinkSubmission {
    let delivery: TextDelivery
    let card: LinkCard
    let confirmedRecipient: String
}

/// An external URL is a frozen review of one visible message. It does not
/// request a preview or open anything until the user confirms the exact URL.
struct ChatWebLink: Equatable, Identifiable {
    enum Source: Equatable {
        case card(LinkCard)
        case quotedCard(LinkCard, target: MessageKey)
        case plain(String)
    }
    let id: MessageKey
    let source: Source
    let address: URL

    var card: LinkCard? {
        switch source {
        case .card(let card), .quotedCard(let card, _): card
        case .plain: nil
        }
    }
    var isQuoted: Bool { if case .quotedCard = source { return true }; return false }
    var host: String {
        let port = address.port.map { ":\($0)" } ?? ""
        return (address.host(percentEncoded: true) ?? "") + port
    }

    static func plainAddress(_ text: String) -> URL? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else { return nil }
        return LinkCard.webAddress(raw)
    }
}

@MainActor
protocol LinkSubmissionDriver {
    var account: String { get }
    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome
}

extension FixtureTextDriver: LinkSubmissionDriver {
    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, intent.delivery.account == account, intent.delivery.phase == .submitting,
              intent.delivery.recipient == intent.confirmedRecipient, intent.card.canSend else { return .notSubmitted }
        return .simulated
    }
}

struct ChannelsCoverRequest: Hashable {
    let key: MessageKey
    let epoch: UUID
    let evidence: Data
}

enum ChannelsCoverRead<Image> {
    case ready(Image)
    case retry(ContinuousClock.Instant)
    case unavailable

    var image: Image? {
        if case .ready(let image) = self { return image }
        return nil
    }
}

enum ChannelsCoverRetryPolicy {
    static let delay: Duration = .seconds(10)
    static let visibleAttempts = 2

    static func isTemporary(error: String?, missingReply: Bool) -> Bool {
        missingReply || error == "busy" || error == "transport_unavailable"
    }
}

struct ChannelsCoverReply: Decodable {
    let thread: String
    let serverId: String
    let pixels: Data

    func matches(_ key: MessageKey) -> Bool {
        thread == key.threadID && serverId == key.serverOrLocalID && (1...192 * 1024).contains(pixels.count)
    }
}
