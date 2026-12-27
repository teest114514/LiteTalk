import ChatCore
import WeChatTransport

import CoreGraphics
import Foundation
import Network
import Observation
#if os(iOS)
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UserNotifications
#endif

typealias ForegroundReceiveWake = WeChatTransport.ForegroundReceiveWake

struct PatSendReply: Decodable {
    let serviceCode: Int32
    let patSuffix: String?
    let serverMessageId: String?
    let clientMessageId: String?
    let localId: UInt32?
    let createdAt: UInt32?
}

struct GroupNoteSendReply: Decodable {
    let chatUsername: String
    let noteId: String
    let title: String
    let renderedBody: String
    let accepted: Bool
    let serviceCode: Int32
    let serverMessageId: String?
    let serverCreateTime: UInt32
    let clientId: String
}

private extension KeyedDecodingContainer {
    func decodeFlexInt(forKey key: Key) -> Int? {
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let s = try? decodeIfPresent(String.self, forKey: key), let v = Int(s.trimmingCharacters(in: .whitespaces)) { return v }
        return nil
    }

    func decodeFlexInt64(forKey key: Key) -> Int64? {
        if let v = try? decodeIfPresent(Int64.self, forKey: key) { return v }
        if let s = try? decodeIfPresent(String.self, forKey: key), let v = Int64(s.trimmingCharacters(in: .whitespaces)) { return v }
        return nil
    }

    func decodeFlexString(forKey key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let v = try? decodeIfPresent(Int64.self, forKey: key) { return String(v) }
        return nil
    }
}

enum RedPacketAction {
    case check, open, detail(RedPacketReply.Page?)

    var command: [String: Any] {
        switch self {
        case .check: return ["kind": "check"]
        case .open: return ["kind": "open"]
        case .detail(nil): return ["kind": "detail"]
        case .detail(let page?):
            return ["kind": "detail", "page": ["offset": page.offset, "beforeTimestamp": page.beforeTimestamp]]
        }
    }
}

struct PaymentServiceReply: Decodable {
    let retcode: Int?
    let retmsg: String?
    let trans_status: Int?
    let paySubType: Int?
    let status_desc: String?
    let fee: Int64?
    let payer_name: String?
    let receiver_name: String?
    let pay_time: String?
    let modify_time: String?

    private enum CodingKeys: String, CodingKey {
        case retcode, retmsg
        case paySubType = "pay_sub_type"
        case trans_status, status_desc, fee, payer_name, receiver_name, pay_time, modify_time
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        retcode = c.decodeFlexInt(forKey: .retcode)
        retmsg = c.decodeFlexString(forKey: .retmsg)
        trans_status = c.decodeFlexInt(forKey: .trans_status)
        paySubType = c.decodeFlexInt(forKey: .paySubType)
        status_desc = c.decodeFlexString(forKey: .status_desc)
        fee = c.decodeFlexInt64(forKey: .fee)
        payer_name = c.decodeFlexString(forKey: .payer_name)
        receiver_name = c.decodeFlexString(forKey: .receiver_name)
        pay_time = c.decodeFlexString(forKey: .pay_time)
        modify_time = c.decodeFlexString(forKey: .modify_time)
    }
}

struct NativeReply: Decodable {
    let verifiedFile: AttachmentReceipt?
    let verifiedVideo: VideoFileReceipt?
    let verifiedForwardStandard: OriginalPictureReceipt?
    let verifiedPicture: OriginalPictureReceipt?
    let verifiedTranscodedPicture: OriginalPictureReceipt?
    let kind: String
    let cloudFavoritesPage: CloudFavoritesPage?
    let cloudFavoriteCatalog: CloudFavoriteCatalog?
    let cloudFavoriteTagIndex: CloudFavoriteTagIndex?
    let cloudFavoriteDetail: CloudFavoriteRecord?
    let cloudFavoriteWrite: CloudFavoriteReceipt?
    let momentsRecord: String?
    let moments: MomentsSnapshot?
    let momentsUserPage: MomentsUserPageReply?
    let momentsSync: MomentsSyncReply?
    let momentPost: MomentPost?
    let rawXML: String?
    let momentDeleted: Bool?
    let momentsOutcome: MomentsOutcome?
    let momentsPublishOutcome: MomentsPublishOutcome?
    let momentsReadError: MomentsReadFailure?
    let momentsMediaKind: String?
    let momentsMediaError: MomentMediaDiagnostic?
    let error: String?
    let syncTransport: String?
    let account: String?
    let pairedAccountHint: String?
    let pairedProfile: Data?
    let pairingDiagnosticCode: String?
    let connectionDiagnosticCode: String?
    let ownNickname: String?
    let qr: [UInt8]?
    let qrScanSeconds: Int?
    let qrApprovalSeconds: Int?
    let qrRefreshesRemaining: Int?
    let savedLoginUpdated: Bool?
    let sessionRenewed: Bool?
    let renewalResult: String?
    let pairingSeconds: Int?
    let lanState: String?
    let page: SyncPage?
    let serverID: String?
    let historyDigest: String?
    let accepted: Bool?
    let directory: DirectoryPage?
    let directoryNames: [ContactProfile]?
    let directoryTools: DirectoryToolSnapshot?
    let directoryOutcome: DirectoryToolOutcome?
    let openIMDeleted: Set<String>?
    let openIMContactCursor: [UInt8]?
    let sharedCursor: [UInt8]?
    let openIMRefresh: [String]?
    let labels: [ContactLabel]?
    let webA8Key: WeChatWebResolution?
    let sessionId: String?
    let bootUrl: String?
    let launchInfo: MiniProgramLaunchInfo?
    let metadata: MiniProgramMetadata?
    let appConfig: MiniProgramAppConfig?
    let mime: String?
    let bodyBase64: String?
    let progress: MiniProgramLaunchProgress?
    let logs: [String]?
    let ok: Bool?
    let result: JSONAnyValue?
    let starred: [MiniProgramUsageItem]?
    let recent: [MiniProgramUsageItem]?
    let items: [MiniProgramMetadata]?
    let searchResults: [MiniProgramSearchItem]?
    let searchId: String?
    let nextOffset: UInt32?
    let hasMore: Bool?
    let contact: ContactProfile?
    let conversationContacts: [ContactProfile]?
    let roster: GroupRoster?
    let avatar: ContactAvatarReply?
    let channelsCover: ChannelsCoverReply?
    let imagePreview: Data?
    let previewLimited: Bool?
    let pictureMotion: PictureMotionPayload?
    let mediaGroups: [MediaGroupBackfill?]?
    let library: StickerLibraryResult?
    let stickerServiceCode: Int32?
    let forwarded: ForwardedText?
    let expanded: ChatMessage?
    let patReply: PatSendReply?
    let groupNoteReply: GroupNoteSendReply?
    let paymentKey: String?
    let paymentReply: PaymentServiceReply?
    let redPacketReply: RedPacketReply?
    let dataType: UInt32?
    let fileExt: String?
    let title: String?
    let mediaBytes: Data?
    let discovery: FriendDiscovery?
    let remark: ContactRemarkSnapshot?
    let remarkOutcome: ContactRemarkResult?
    let contactPrivacy: ContactPrivacySnapshot?
    let privacyOutcome: ContactPrivacyResult?
    let contactRemoval: ContactRemovalSnapshot?
    let removalOutcome: ContactRemovalResult?
    let groupCreation: GroupCreationResult?
    let groupManagement: GroupManagementRead?
    let groupQRCode: GroupQRCodePayload?
    let groupAnnouncement: GroupAnnouncement?
    let mobileFeature: MobileFeatureReply?
    let saved: Bool?
    let groupEdit: GroupEditResult?
    let threadPreferences: ThreadPreferences?
    let threadPreferenceOutcome: ThreadPreferenceResult?
    let readOutcome: ConversationReadResult?
    let push: ForegroundPushSnapshot?
    let heartbeat: ForegroundHeartbeatReply?
    let contactChanges: ContactChangePage?
    let contactObservation: ContactChangeObservation?
    let logout: AccountLogoutReceipt?
    let callDecline: CallDeclineReceipt?
    let voiceCall: VoiceCallReceipt?
    let typingPushes: [InboundTypingEvent]?
    let callDropped: [String: Int]?

    private enum CodingKeys: String, CodingKey {
        case cloudFavoritesPage, cloudFavoriteTagIndex, cloudFavoriteCatalog, cloudFavoriteDetail, cloudFavoriteWrite
        case momentsRecord, moments, momentsUserPage, momentsSync, momentPost, rawXML, momentDeleted, momentsOutcome, momentsPublishOutcome, momentsReadError, momentsMediaKind, momentsMediaError, verifiedFile, verifiedVideo, verifiedForwardStandard, verifiedPicture, verifiedTranscodedPicture, kind, error, account, pairedAccountHint, pairedProfile, pairingDiagnosticCode, connectionDiagnosticCode, ownNickname, qr, page, serverID, historyDigest, accepted, directory, directoryNames, directoryTools, directoryOutcome, openIMDeleted, openIMContactCursor, sharedCursor, openIMRefresh, labels, contact, roster, avatar, channelsCover, conversationContacts,
             webA8Key,
             sessionId, bootUrl, launchInfo, metadata, appConfig, mime, bodyBase64, progress, logs, ok, result, starred, recent, items,
             imagePreview, previewLimited, pictureMotion, mediaGroups, library, stickerServiceCode, forwarded, expanded, discovery, remark, remarkOutcome, contactPrivacy,
             qrScanSeconds, qrApprovalSeconds, qrRefreshesRemaining, savedLoginUpdated, sessionRenewed, renewalResult, pairingSeconds, lanState,
             privacyOutcome, contactRemoval, removalOutcome, groupCreation, groupManagement, groupQRCode, groupAnnouncement, saved,
             groupEdit, threadPreferences, threadPreferenceOutcome, readOutcome, push, heartbeat, logout, callDecline, voiceCall,
             typingPushes, callDropped
        case contactChanges = "contact_changes"
        case contactObservation = "contact_observation"
        case searchResults = "search_results"
        case searchId = "search_id"
        case nextOffset = "next_offset"
        case hasMore = "has_more"
        case syncTransport
        case patReply, groupNoteReply, paymentKey, paymentReply, redPacketReply, dataType, fileExt, title, mediaBytes, mobileFeature
    }
}

struct JSONAnyValue: Decodable, Sendable {
    let jsonString: String

    private static func quote(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let wrapped = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(wrapped.dropFirst().dropLast())
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.jsonString = "null"
        } else if let b = try? container.decode(Bool.self) {
            self.jsonString = b ? "true" : "false"
        } else if let i = try? container.decode(Int64.self) {
            self.jsonString = String(i)
        } else if let n = try? container.decode(Double.self) {
            self.jsonString = n.isFinite ? String(n) : "null"
        } else if let s = try? container.decode(String.self) {
            self.jsonString = Self.quote(s)
        } else if let arr = try? container.decode([JSONAnyValue].self) {
            self.jsonString = "[" + arr.map(\.jsonString).joined(separator: ",") + "]"
        } else if let dict = try? container.decode([String: JSONAnyValue].self) {
            let pairs = dict.map { "\(Self.quote($0.key)):\($0.value.jsonString)" }
            self.jsonString = "{" + pairs.joined(separator: ",") + "}"
        } else {
            self.jsonString = "null"
        }
    }
}

struct MediaGroupBackfill: Decodable, Equatable {
    let id: String
    let count: Int?
    let groupType: Int?
}

enum LogoutOutcome: String, Codable {
    case submitting, confirmed, rejected, unknown, localOnly
    case notSubmitted = "not_submitted"
}

struct AccountLogoutReceipt: Decodable, Equatable {
    let account: String
    let operation: UUID
    let outcome: LogoutOutcome
    let credentialsCleared: Bool
    let serviceCode: Int32?

    var verifiedShape: Bool {
        switch outcome {
        case .confirmed: serviceCode == 0
        case .rejected: serviceCode.map { $0 != 0 } == true
        case .unknown: serviceCode == nil
        case .notSubmitted: serviceCode == nil
        case .submitting, .localOnly: false
        }
    }
}

/// Holds only terminal intent/receipts, never session credentials. On restart
/// an unresolved intent blocks restoration and is never submitted again.
struct AccountLogoutJournal {
    struct Record: Codable, Equatable {
        let account: String
        let operation: UUID
        var outcome: LogoutOutcome
        var credentialsCleared: Bool

        var title: String {
            switch outcome {
            case .localOnly: AppLanguage.text("已在本机退出，未向微信发送退出请求。")
            case .submitting, .unknown: AppLanguage.text("已断开本机，服务器退出结果未确认。")
            case .confirmed: AppLanguage.text("微信已确认退出。")
            case .rejected: AppLanguage.text("微信未接受退出请求。本机已断开。")
            case .notSubmitted: AppLanguage.text("未向微信提交退出。本机已断开。")
            }
        }
    }

    private struct Stored: Codable {
        var version = 1
        let account: String
        var record: Record?
    }
    let account: String
    let disk: any InboxPersistence

    func load() throws -> Record? {
        guard let data = try disk.load() else { return nil }
        guard data.count <= 4_096 else { throw InboxError.invalidSnapshot }
        let saved = try JSONDecoder().decode(Stored.self, from: data)
        guard saved.version == 1, saved.account == account,
              saved.record.map({ $0.account == account }) ?? true else {
            throw InboxError.invalidSnapshot
        }
        return saved.record
    }

    func signOutLocally(retained: Bool) throws -> Record {
        if let prior = try load() { return prior }
        let record = Record(account: account, operation: UUID(), outcome: .localOnly,
                            credentialsCleared: !retained)
        try save(record)
        return record
    }

    func begin(operation: UUID = UUID()) throws -> Record {
        _ = try load()
        let record = Record(account: account, operation: operation, outcome: .submitting, credentialsCleared: false)
        try save(record)
        return record
    }

    func settle(_ intent: Record, reply: AccountLogoutReceipt?) throws -> Record? {
        guard let current = try load(), current == intent, intent.outcome == .submitting else { return nil }
        var record = current
        if let reply, reply.verifiedShape, reply.operation == intent.operation, reply.account == account {
            record.outcome = reply.outcome
            record.credentialsCleared = reply.credentialsCleared
        } else {
            record.outcome = .unknown
        }
        try save(record)
        return record
    }

    func markCredentialsCleared(for expected: Record) throws -> Record? {
        guard var current = try load(), current == expected else { return nil }
        current.credentialsCleared = true
        try save(current)
        return current
    }

    func allowNewRecord(after expected: Record) throws -> Bool {
        guard try load() == expected else { return false }
        try save(nil)
        return true
    }

    func save(_ record: Record?) throws {
        try disk.save(JSONEncoder().encode(Stored(account: account, record: record)))
    }
}

extension ReceiveLinkState {
    var title: String {
        switch self {
        case .starting: AppLanguage.text("正在启动前台接收")
        case .listening: AppLanguage.text("前台自动接收")
        case .reconnecting: AppLanguage.text("正在重连，期间会检查新消息")
        case .polling: AppLanguage.text("前台备用心跳接收")
        }
    }
}

struct ForegroundPushSnapshot: Decodable {
    typealias State = ReceiveLinkState

    let state: State
    let messagesPending: Bool
    var contactsPending: Bool? = nil
    var catchUpPending: Bool? = nil
    var momentsPending: Bool? = nil
    var favoritesPending: Bool? = nil
    var openIMSyncPending: Bool? = nil
    var openIMContactSequence: UInt32? = nil
    var typingPushesPending: Bool? = nil
    var clawbotSyncPending: Bool? = nil
    var clawbotContactPending: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case state
        case messagesPending = "messages_pending"
        case contactsPending = "contacts_pending"
        case catchUpPending = "catch_up_pending"
        case momentsPending = "moments_pending"
        case favoritesPending = "favorites_pending"
        case openIMSyncPending = "openim_sync_pending"
        case openIMContactSequence = "openim_contact_sequence"
        case typingPushesPending = "typing_pushes_pending"
        case clawbotSyncPending = "clawbot_sync_pending"
        case clawbotContactPending = "clawbot_contact_pending"
    }
}

struct ForegroundHeartbeatReply: Decodable {
    let messagesPending: Bool
    var openIMSyncPending: Bool? = nil
    var momentsPending: Bool? = nil
    let nextSeconds: Int
}

// Hints survive a busy composer, an uncommitted read, and a lost long link.
// Only a committed page drain clears work; retries here are read-only.
struct ForegroundInboxPlan {
    var scheduling: ReceiveSchedule
    var pending: Bool { scheduling.pending }
    var liveHintPending: Bool { scheduling.liveHintPending }
    var quietCatchUp: Bool { scheduling.quietCatchUp }
    var messageNoticeSince: Date { scheduling.messageNoticeSince }

    var nextStart: ContinuousClock.Instant? { get { scheduling.nextStart } set { scheduling.nextStart = newValue } }
    var started: Bool { get { scheduling.started } set { scheduling.started = newValue } }
    var liveSince: Date? { get { scheduling.liveSince } set { scheduling.liveSince = newValue } }
    var needsPushSnapshot: Bool { get { scheduling.needsPushSnapshot } set { scheduling.needsPushSnapshot = newValue } }
    var snapshotRetryAt: ContinuousClock.Instant? { get { scheduling.snapshotRetryAt } set { scheduling.snapshotRetryAt = newValue } }
    var unregisteredCheckAt: ContinuousClock.Instant? { get { scheduling.unregisteredCheckAt } set { scheduling.unregisteredCheckAt = newValue } }
    var maintenanceAt: ContinuousClock.Instant? { get { scheduling.maintenanceAt } set { scheduling.maintenanceAt = newValue } }
    var contacts = ForegroundContactPlan()
    var openIMContactHint: UInt32?
    var openIMSyncHint = false
    var openIMRetryAt: ContinuousClock.Instant?
    var openIMFailures = 0
    var clawbotSyncHint = false
    var clawbotContactHint = false
    var clawbotRetryAt: ContinuousClock.Instant?
    var clawbotFailures = 0
    var directoryNames = DirectoryNameSchedule()
    var groupRosters = ForegroundRosterSchedule()
    var groupDetails = ForegroundRosterSchedule()
    var directoryNameRound: UUID?
    var nicknameAttempts = 0
    var stickerRefreshNeeded = true
    var stickerRevision: UUID?
    var nextStickerRefresh: ContinuousClock.Instant?
    var stickerRefreshFailures = 0
    var expansions: [MessageKey: (attempts: Int, retry: ContinuousClock.Instant)] = [:]
    var nextExpansion: ContinuousClock.Instant?

    init(catchUpOnReturn: Bool = false, foregroundStartedAt: Date = .now) {
        scheduling = .init(catchUpOnReturn: catchUpOnReturn, foregroundStartedAt: foregroundStartedAt)
    }

    mutating func observe(_ snapshot: ForegroundPushSnapshot, backlog: Bool = false, hasCursor: Bool = true,
                          at now: ContinuousClock.Instant) {
        if snapshot.contactsPending == true { contacts.hinted = true }
        if let sequence = snapshot.openIMContactSequence, sequence != 0 || openIMContactHint == nil {
            openIMContactHint = sequence
        }
        if snapshot.openIMSyncPending == true { openIMSyncHint = true }
        if snapshot.clawbotSyncPending == true { clawbotSyncHint = true }
        if snapshot.clawbotContactPending == true { clawbotContactHint = true }
        if snapshot.state == .listening, scheduling.previousPushState != .listening {
            stickerRefreshNeeded = true
            stickerRefreshFailures = 0
        }
        scheduling.observe(snapshot.state, messagesPending: snapshot.messagesPending,
                           catchUpPending: snapshot.catchUpPending == true,
                           backlog: backlog, hasCursor: hasCursor, at: now)
    }

    enum HeartbeatResult {
        case received(ForegroundHeartbeatReply), notNeeded, busy, failed
    }

    mutating func resumeExistingLink(at date: Date) {
        scheduling.resumeExistingLink(at: date)
        contacts.hinted = true
    }
    func shouldHeartbeat(at now: ContinuousClock.Instant, busy: Bool) -> Bool { scheduling.shouldHeartbeat(at: now, busy: busy) }
    mutating func completeHeartbeat(_ result: HeartbeatResult, at now: ContinuousClock.Instant) {
        switch result {
        case .received(let reply):
            scheduling.completeHeartbeat(.received(messagesPending: reply.messagesPending, nextSeconds: reply.nextSeconds), at: now)
        case .notNeeded: scheduling.completeHeartbeat(.notNeeded, at: now)
        case .busy: scheduling.completeHeartbeat(.busy, at: now)
        case .failed: scheduling.completeHeartbeat(.failed, at: now)
        }
    }
    func shouldRefresh(at now: ContinuousClock.Instant, busy: Bool) -> Bool { scheduling.shouldRefresh(at: now, busy: busy) }
    mutating func scheduleMaintenance(at time: ContinuousClock.Instant) { scheduling.scheduleMaintenance(at: time) }
    func nextWake(at now: ContinuousClock.Instant, busy: Bool, storageLimited: Bool) -> ContinuousClock.Instant {
        scheduling.nextWake(at: now, busy: busy, storageLimited: storageLimited)
    }
    mutating func completed(_ committed: Bool, backlog: Bool = false, at now: ContinuousClock.Instant) {
        scheduling.completed(committed, backlog: backlog, at: now)
    }
}

struct ForegroundContactPlan {
    enum Work: Equatable { case page, lookup(String) }
    var hinted = true
    private var lastPeer: String?
    private var nextPage: ContinuousClock.Instant?
    private var nextPoll: ContinuousClock.Instant?
    private var nextLookup: ContinuousClock.Instant?
    private var preferLookup = false

    mutating func work(_ state: ContactChangeCheckpoint, hasMessageCursor: Bool,
                       at now: ContinuousClock.Instant) -> Work? {
        let periodic = nextPoll.map { now >= $0 } ?? true
        let page = (hinted || state.more || periodic) && (hasMessageCursor || !state.cursor.isEmpty) &&
            (nextPage.map { now >= $0 } ?? true)
        let lookup = !state.pending.isEmpty && (nextLookup.map { now >= $0 } ?? true)
        // Alternate during a backlog. Rotate past an unavailable peer so it
        // cannot block everybody else's display updates.
        if lookup && (!page || preferLookup) {
            let peer = lastPeer.flatMap { previous in state.pending.lazy.filter { $0 > previous }.min() }
                ?? state.pending.min()
            if let peer {
                lastPeer = peer
                preferLookup = false
                return .lookup(peer)
            }
        }
        if page {
            preferLookup = true
            return .page
        }
        return nil
    }

    mutating func completed(_ work: Work, committed: Bool, at now: ContinuousClock.Instant) {
        switch work {
        case .page:
            if committed {
                hinted = false
                nextPoll = now + .seconds(5 * 60)
            }
            nextPage = now.advanced(by: .seconds(committed ? 2 : 20))
        case .lookup:
            nextLookup = now.advanced(by: .seconds(committed ? 1 : 5))
        }
    }
}

enum NativeConnectionPhase: Equatable {
    case idle, requesting, waiting, scanned, approved, finishing, resuming, connected, loggingOut, closing, failed(String)

    var title: String {
        switch self {
        case .idle: AppLanguage.text("未连接")
        case .requesting: AppLanguage.text("正在请求登录")
        case .waiting: AppLanguage.text("等待扫码")
        case .scanned: AppLanguage.text("已扫码，等待授权")
        case .approved: AppLanguage.text("已获授权")
        case .finishing: AppLanguage.text("正在确认账户")
        case .resuming: AppLanguage.text("正在恢复授权连接")
        case .connected: AppLanguage.text("已连接")
        case .loggingOut: AppLanguage.text("正在退出微信")
        case .closing: AppLanguage.text("正在断开")
        case .failed(let reason): reason
        }
    }
}

enum NativePairingOpenResult {
    case opened, inboxUnavailable, interrupted
    case rejected(message: String, accountHint: String?, diagnostic: String?)
}

private struct AccountSession {
    var link: NativeLink?
    var lease = UUID()
    var receptionGeneration: UInt64 = 0

    func owns(_ owner: NativeLink, lease requested: UUID) -> Bool {
        link === owner && lease == requested
    }
}

/// Restoring a saved login stays bound to the same configured account,
/// installation, and authorized transport.
@MainActor
@Observable
final class NativeWorkspace: TextSubmissionDriver, PictureSubmissionDriver, FileSubmissionDriver, VideoSubmissionDriver, VoiceSubmissionDriver, StickerSubmissionDriver, RecallDriver, LinkSubmissionDriver, FriendAcceptanceDriver, ContactRemarkDriver, ContactPrivacyDriver, ContactRemovalDriver, GroupCreationDriver, GroupEditDriver, ThreadPreferenceDriver, ConversationReadDriver, DiskFileSubmissionDriver {
    let account: String
    let profile: Data
    var ownNickname: String?
    var accountDisplayName: String { phase == .connected ? ownNickname ?? account : account }
    let installation: UUID?
    private let phoneVault: Data?
    private let phoneDiscovery: Bool
    var isPhoneDirectSetup: Bool { phoneVault != nil }
    let directRouteCoverage: DirectPhoneRouteCoverage?
    @ObservationIgnored private let logoutDisk: (any InboxPersistence)?
    @ObservationIgnored private var accountSession = AccountSession()
    let miniProgramBindings = MiniProgramSessionBindings<NativeLink, RustMiniProgramPackage>()
    private(set) var link: NativeLink? {
        get { accountSession.link }
        set { accountSession.link = newValue }
    }
    private(set) var lease: UUID {
        get { accountSession.lease }
        set { accountSession.lease = newValue }
    }
    private var accountStore: DemoStore? {
        didSet {
            if accountStore?.snapshot.account == account { accountStore?.resumeMediaCleanup() }
        }
    }
    @ObservationIgnored private var localInboxOpenTask: Task<DemoStore?, Never>?
    @ObservationIgnored lazy var localFavorites = FavoritesLibrary(account: account)
    var cloudFavoritesWriting = false
    var cloudFavoritesHint: UUID?
    @ObservationIgnored var libraryJournal: StickerLibraryJournal?
    @ObservationIgnored var libraryMutationRunning = false
    var refreshedStickerLibrary: StickerLibraryResult?
    var stickerLibraryUpdate = UUID()
    @ObservationIgnored var activeScopedSends = 0
    @ObservationIgnored var activeAutomaticMediaFetches = 0
    @ObservationIgnored var automaticBusyRetries: [AutomaticMediaItem.Slot: Int] = [:]
    var hasBlockingScopedSend: Bool { activeScopedSends > activeAutomaticMediaFetches }
    @ObservationIgnored var readingForward = false
    @ObservationIgnored var friendJournal: FriendRequestJournal?
    @ObservationIgnored var friendDiscovery: (match: FriendDiscovery, until: ContinuousClock.Instant)?
    @ObservationIgnored var miniProgramMetadataCache: [String: MiniProgramMetadata] = [:]
    @ObservationIgnored var miniProgramMetadataInFlight: Set<String> = []
    @ObservationIgnored var miniProgramUsageCache: (account: String, starred: [MiniProgramUsageItem], recent: [MiniProgramUsageItem])?
    @ObservationIgnored var miniProgramLocalLaunchTimes: [String: UInt32] = [:]
    @ObservationIgnored var miniProgramCoverCache: [String: Data] = [:]
    @ObservationIgnored var miniProgramCoverInFlight: Set<String> = []
    @ObservationIgnored var friendDiscoveryEpoch = UUID()
    @ObservationIgnored var discoveringFriend = false
    @ObservationIgnored var submittingFriend = false
    @ObservationIgnored var remarkSnapshot: ContactRemarkSnapshot?
    @ObservationIgnored var workingContactEdit = false
    @ObservationIgnored var remarkEpoch = UUID()
    @ObservationIgnored var privacySnapshot: ContactPrivacySnapshot?
    @ObservationIgnored var privacyEpoch = UUID()
    @ObservationIgnored var removalSnapshot: ContactRemovalSnapshot?
    @ObservationIgnored var removalEpoch = UUID()
    @ObservationIgnored var groupManagementSnapshot: GroupManagementSnapshot?
    @ObservationIgnored var groupManagementEpoch = UUID()
    @ObservationIgnored var openIMContactsSyncedLease: UUID?
    var updatingOpenIMContacts = false
    var openIMSyncError: String?
    @ObservationIgnored var peerStatusCheckedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored var threadPreferenceSnapshot: ThreadPreferences?
    @ObservationIgnored var threadPreferenceEpoch = UUID()
    @ObservationIgnored var diskFileSignal: FileTransferSignal?
    var appInForeground = false
    @ObservationIgnored var foregroundStartedAt: Date?
    @ObservationIgnored var foregroundNoticeDrain = ForegroundNoticeDrain()
    @ObservationIgnored var passivePhoneReceive = false
    @ObservationIgnored var backgroundReceiveSince: Date?
    var downloadQueueRevision = UUID()
    @ObservationIgnored var mediaQueueReadRetries = 0
    @ObservationIgnored var mediaCatchUpFrom: (account: String, date: Date)?
    @ObservationIgnored var catchUpOnReusedLinkAt: Date?
    // The socket generation survives a short background visit. Reads and
    // notifications admitted in the old scene must not survive it.
    @ObservationIgnored var receptionSceneEpoch = UUID()
    var directNetworkAvailable: Bool?
    var directSyncUnreachable = false
    private var phoneCredentialKnown = false
    private var needsSavedDeviceApproval = false
    private(set) var pairingUsesSavedDevice = false
    private(set) var explicitLoginUntil: ContinuousClock.Instant?
    @ObservationIgnored private var explicitLoginID: UUID?
    @ObservationIgnored private var loginJournal: NativeLoginJournal?
    private(set) var loginStage: NativeLoginJournal.Stage?
    private(set) var interruptedLogin = false
    private(set) var connectionDiagnosticCode: String?
    var offersSavedDeviceApproval: Bool {
        DirectRestorePolicy.offersManualDeviceApproval(phoneDirect: isPhoneDirectSetup,
            discovering: phoneDiscovery, hasSavedDevice: savedOnDevice, blockedByLogout: logoutRecord != nil)
    }
    var prefersSavedDeviceApproval: Bool { offersSavedDeviceApproval && needsSavedDeviceApproval }
    var canRequestSavedDeviceApproval: Bool {
        guard offersSavedDeviceApproval, appInForeground, canAccessPairingData,
              !vaultBusy, installation != nil, directNetworkAvailable != false else { return false }
        switch phase {
        case .idle, .failed: return true
        default: return false
        }
    }
    var canRequestPairing: Bool {
        phoneDiscovery || !isPhoneDirectSetup || phoneCredentialKnown
    }
    var loginProgressTitle: String {
        switch loginStage {
        case .restore: AppLanguage.text("正在验证已保存的会话…")
        case .device: AppLanguage.text("正在请求另一台设备确认…")
        case .qr: AppLanguage.text("正在获取二维码…")
        case .renewal: AppLanguage.text("正在更新会话授权…")
        case .verifying: AppLanguage.text("正在核对并打开账号…")
        default: connectionTitle
        }
    }

    var connectionTitle: String {
        guard isPhoneDirectSetup else { return phase.title }
        if directNetworkAvailable == false, savedOnDevice || phase == .connected || phase == .resuming {
            return AppLanguage.text("离线")
        }
        if phase == .resuming || (phase == .connected && directSyncUnreachable) {
            return AppLanguage.text("正在重连")
        }
        if pairingUsesSavedDevice && phase == .scanned {
            return AppLanguage.text("等待另一台设备确认")
        }
        return phase.title
    }
    #if os(iOS)
    @ObservationIgnored private var foregroundReturnRestore = ForegroundReturnRestore()
    @ObservationIgnored private var foregroundRestoreTask: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored var parkedSessionLease: UUID?
    @ObservationIgnored var directPathMonitor: NWPathMonitor?
    @ObservationIgnored private var directPathToken = UUID()
    @ObservationIgnored private var directPathInterfaces: [String]?
    @ObservationIgnored private var directRestorePaused = false
    #endif
    @ObservationIgnored var renewalEvidence = SessionRenewalEvidence()
    var receptionGeneration: UInt64 {
        get { accountSession.receptionGeneration }
        set { accountSession.receptionGeneration = newValue }
    }
    @ObservationIgnored var receptionTask: Task<Void, Never>?
    @ObservationIgnored var receptionWake: ForegroundReceiveWake?
    @ObservationIgnored var contactProfileBackfillTask: Task<Void, Never>?
    @ObservationIgnored var remoteTypingExpiry: Task<Void, Never>?
    @ObservationIgnored var remoteTyping = RemoteTypingTracker()
    var remoteTypingVersion = 0
    @ObservationIgnored var callNoticeExpiry: Task<Void, Never>?
    var callNotices = ForegroundCallNotices()
    var decliningCall: String?
    @ObservationIgnored private var callToastExpiry: Task<Void, Never>?
    var callActionNotice: String? {
        didSet {
            callToastExpiry?.cancel()
            callToastExpiry = nil
            guard callActionNotice != nil else { return }
            callToastExpiry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.callActionNotice = nil
            }
        }
    }
    #if os(iOS)
    let voiceAudio = CallDeviceAudio()
    var avatarEpoch = UUID()
    @ObservationIgnored var avatarCache = ContactAvatarCache<UIImage>(
        limit: ContactAvatarMemoryPolicy.entries, byteLimit: ContactAvatarMemoryPolicy.bytes
    )
    @ObservationIgnored private(set) lazy var avatarDiskCache: ContactAvatarDiskCache? = {
        guard let root = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return nil }
        return .init(directory: ContactAvatarDiskCache.accountDirectory(account, beneath:
            root.appendingPathComponent("XiaoeMei-Avatars", isDirectory: true)))
    }()
    @ObservationIgnored var avatarInFlight = false
    @ObservationIgnored var channelsCoverCache = ForegroundImageCache<ChannelsCoverRequest, ChannelsCoverRead<UIImage>>(limit: 24)
    @ObservationIgnored var channelsCoverBudget = 24
    @ObservationIgnored var voiceTask: Task<Void, Never>?
    @ObservationIgnored var videoTask: Task<Void, Never>?
    var voiceDisplay: VoiceCallDisplay?
    @ObservationIgnored var reportedCallRecovery = false
    var callVideoReceiver: CallVideoReceiver?
    var callHasPicture = false
    var callVideoRotated = false
    var callRemoteVideoPaused = false
    @ObservationIgnored var callDownlinkRevision: UInt64 = 0
    var conferenceVideoChoices: [ConferenceVideoChoice] = []
    var conferenceVideoFocus: UInt32?
    var conferenceVideoUnavailable = false
    var callMicAllowed = false
    var callCameraAllowed = false
    var callCameraStatus: CallCameraStatus = .unavailable
    var callCameraPosition: AVCaptureDevice.Position = .front
    var callCameraPreview: AVCaptureVideoPreviewLayer?
    @ObservationIgnored var cameraPort: CallVideoPort?
    @ObservationIgnored var callCamera: CallCameraCapture?
    @ObservationIgnored var cameraWanted = false
    @ObservationIgnored var cameraGeneration: UInt32 = 0
    @ObservationIgnored var cameraSupportsPictureInPicture = false
    @ObservationIgnored var systemPictureInPicture: CallPictureInPicture?
    @ObservationIgnored var pictureInPictureReturn: Task<Void, Never>?
    @ObservationIgnored var resumeInlineVideo = false
    var pictureInPictureCallID: String?
    var backgroundPictureInPictureCallID: String?
    var allowsBackgroundVoice = false
    @ObservationIgnored var audioRecoveryTask: Task<Void, Never>?
    #endif
    @ObservationIgnored var mediaMonitor: NWPathMonitor?
    @ObservationIgnored var mediaMonitorToken = UUID()
    static let maxConcurrentAutomaticMedia = 4
    @ObservationIgnored var automaticMediaTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var activeAutomaticSlots: Set<AutomaticMediaItem.Slot> = []
    var automaticMediaTask: Task<Void, Never>? { automaticMediaTasks.values.first }
    @ObservationIgnored var mediaResumeWake: (at: ContinuousClock.Instant, task: Task<Void, Never>)?
    @ObservationIgnored var mediaClearingPending = false
    @ObservationIgnored var mediaQueueBlockedAccount: String?
    var automaticMediaQueueIssue: String?
    @ObservationIgnored var automaticMediaToken = UUID()
    @ObservationIgnored var mediaScanAfter: SQLiteInbox.MediaArrival?
    @ObservationIgnored var mediaSelectionTurn = 0
    @ObservationIgnored var automaticMediaQueue = AutomaticMediaQueue()
    @ObservationIgnored var nextAutomaticMediaAfter: ContinuousClock.Instant?
    var automaticMediaCache = AutomaticMediaCache()
    @ObservationIgnored var inFlightStickers: [String: Task<Data, Error>] = [:]
    @ObservationIgnored var inFlightPreviews: [String: Task<PicturePresentation, Error>] = [:]
    #if os(iOS)
    var mediaStills = MediaStillCache()
    #endif
    @ObservationIgnored var mediaSessionBudget = 64 * MediaDownloadPolicy.mib
    var mediaNetwork = MediaDownloadNetwork()
    var automaticMediaActivity = AutomaticMediaActivity()
    var automaticMediaWaiting = 0
    var verifiedStickerCacheRevision = UUID()
    var automaticMediaCachedBytes: UInt64 = 0
    let momentsFeed = MomentsFeedStore()
    @ObservationIgnored var syncingMomentsInteractions = false
    @ObservationIgnored var syncingClawBot = false
    @ObservationIgnored var scheduledRenewalRunning = false
    @ObservationIgnored var nextScheduledRenewalCheckAt: ContinuousClock.Instant?
    @ObservationIgnored var lastMomentsSyncAt: ContinuousClock.Instant?
    @ObservationIgnored var momentsSyncHinted = false
    var diskFileProgress: DiskFileProgress?
    var completedUploadOffers: [(operation: String, deadline: ContinuousClock.Instant)] = []
    var manualDownloadJournal = LocalDownloadJournal()
    struct ForegroundChatNotice: Identifiable {
        let id = UUID()
        let message: MessageKey
        let expires: ContinuousClock.Instant
    }
    var foregroundChatNotice: ForegroundChatNotice?
    var foregroundMessageDiagnostic: String?
    @ObservationIgnored var foregroundChatNoticeExpiry: Task<Void, Never>?
    var incomingMobileMigration: IncomingMobileMigrationEvent?
    var activeMobileMigrationSheet: IncomingMobileMigrationEvent?
    @ObservationIgnored var seenMobileMigrationIDs: Set<String> = []
    @ObservationIgnored var incomingMobileMigrationExpiry: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored var foregroundChatSoundPacer = ForegroundChatSoundPacer()
    @ObservationIgnored var foregroundCallSoundPacer = ForegroundCallSoundPacer()
    @ObservationIgnored var foregroundRinging: (cue: ForegroundCallNotices.Ringtone, task: Task<Void, Never>)?
    var activeCallRingtone: ActiveCallRingtoneInfo?
    @ObservationIgnored var cachedMyRingBack: RingBackItemPayload?
    @ObservationIgnored var cachedFriendRingBacks: [String: RingBackItemPayload] = [:]
    @ObservationIgnored var resolvedFinderRingPaths: [String: String] = [:]
    @ObservationIgnored var ringBackCacheLoadedAccount: String?
    @ObservationIgnored var ringBackRefreshTask: Task<Void, Never>?
    @ObservationIgnored var outgoingRingbackTask: Task<Void, Never>?
    @ObservationIgnored var activeRingPlayer: AVPlayer?
    @ObservationIgnored var activeRingFallbackPlayer: AVAudioPlayer?
    @ObservationIgnored var activeRingEndObserver: NSObjectProtocol?
    @ObservationIgnored var activeRingTimeObserver: Any?
    @ObservationIgnored var activeRingStatusObserver: NSKeyValueObservation?
    @ObservationIgnored var activeRingSessionOwned = false
    @ObservationIgnored lazy var backgroundAudioKeepAlive: BackgroundAudioKeepAlive = {
        let controller = BackgroundAudioKeepAlive()
        controller.onResumeCheck = { [weak self] in self?.refreshBackgroundAudioKeepAlive() }
        return controller
    }()
    var backgroundKeepAliveEnabled: Bool = {
        UserDefaults.standard.object(forKey: BackgroundAudioKeepAlive.enabledKey) as? Bool ?? true
    }() {
        didSet {
            UserDefaults.standard.set(backgroundKeepAliveEnabled, forKey: BackgroundAudioKeepAlive.enabledKey)
            if !backgroundKeepAliveEnabled {
                backgroundAudioKeepAlive.stop()
            } else {
                refreshBackgroundAudioKeepAlive()
            }
        }
    }
    var backgroundKeepAlivePauseInLowPower: Bool = {
        UserDefaults.standard.object(forKey: BackgroundAudioKeepAlive.pauseLowPowerKey) as? Bool ?? true
    }() {
        didSet {
            UserDefaults.standard.set(backgroundKeepAlivePauseInLowPower, forKey: BackgroundAudioKeepAlive.pauseLowPowerKey)
            refreshBackgroundAudioKeepAlive()
        }
    }
    @ObservationIgnored var lockedBackgroundHintOnly = false
    @ObservationIgnored var lockedBackgroundAlertsAllowed = true
    @ObservationIgnored var lockedBackgroundSoundAllowed = true
    @ObservationIgnored var lastLockedHintNoticeAt: Date?
    @ObservationIgnored var pendingUnlockSync = false
    #endif
    var phase: NativeConnectionPhase = .idle
    private(set) var qr: Data?
    private(set) var pairingWindow: NativePairingWindow?
    @ObservationIgnored private var pairingStartedOnPhone = false
    private var pairingLAN: NativePairingLAN?
    private(set) var pairingLANStatus: String?
    var inbox: DemoStore?
    private var retainingMessageInboxForReconnect = false

    var hasRetainedAuthorization: Bool {
        guard isPhoneDirectSetup, !phoneDiscovery, canAccessPairingData,
              logoutRecord == nil, !prefersSavedDeviceApproval else { return false }
        return savedOnDevice || !phoneCredentialKnown
    }

    private var canDisplayInboxDuringRestore: Bool {
        hasRetainedAuthorization
    }

    var messagesReconnecting: Bool {
        guard hasRetainedAuthorization else { return false }
        switch phase {
        case .idle, .resuming, .failed: return directNetworkAvailable != false
        case .connected: return directSyncUnreachable || directNetworkAvailable == false || receptionState == .reconnecting
        case .closing: return retainingMessageInboxForReconnect
        default: return false
        }
    }

    var messageInboxForDisplay: DemoStore? {
        guard canAccessPairingData else { return nil }
        let available: DemoStore?
        switch phase {
        case .connected: available = inbox
        case .idle, .resuming, .closing, .failed:
            available = hasRetainedAuthorization ? accountStore : nil
        default: available = nil
        }
        guard let available, available.hasOpenLiveInbox, available.snapshot.account == account else { return nil }
        return available
    }
    private(set) var checking = false
    var syncing = false
    private(set) var savedOnDevice = false
    private(set) var vaultBusy = false
    private(set) var vaultMessage: String?
    var receptionState: ForegroundPushSnapshot.State?
    var lastSyncTransport: String?
    var receiveDiagnostic: String? {
        guard let code = inbox?.lastReceiveCode else { return nil }
        let base: String
        if code == .localData, let detail = inbox?.lastReceiveDetail, !detail.isEmpty {
            base = "\(code.rawValue)(\(detail))"
        } else {
            base = code.rawValue
        }
        return lastSyncTransport.map { "\(base) / \($0)" } ?? base
    }
    var updatingContactChanges = false
    var updatingDirectoryNames = false
    @ObservationIgnored var manualContactSyncHint = false
    @ObservationIgnored var lastPinStateRefreshAt: ContinuousClock.Instant? = nil
    @ObservationIgnored var directoryNameRound = UUID()
    @ObservationIgnored var displayedNamePeers: [String] = []
    @ObservationIgnored var directoryInventory = ForegroundDirectorySchedule()
    @ObservationIgnored var updatingConversationMetadata = false
    private(set) var logoutRecord: AccountLogoutJournal.Record?

    private struct ProfileAccount: Decodable {
        struct Endpoint: Decodable {
            let host: String
            let address: String
        }
        let account: String
        let callRelayEndpoints: [String]?
        let endpoints: [Endpoint]?
        let channelsCoverHosts: [String]?
    }
    let voiceAnswerConfigured: Bool
    let avatarConfigured: Bool
    let channelsCoverConfigured: Bool

    private static func bundledProfile(in bundle: Bundle) -> Data? {
        guard let url = bundle.url(forResource: "XiaoeMeiAuthorizedProfile", withExtension: "json"),
              let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, n > 0, n <= 16_384,
              let data = try? Data(contentsOf: url), data.count == n else { return nil }
        return data
    }

    private static func configuration(in bundle: Bundle) -> (data: Data, phoneVault: Data?)? {
        if let data = bundledProfile(in: bundle) { return (data, nil) }
        #if os(iOS)
        if let direct = (try? DirectPhoneRoutes.load())?.active {
            return (direct.active.data, direct.vaultBinding.data)
        }
        #endif
        return nil
    }

    private static func installationID() -> UUID {
        let key = "xiaomei.native-installation-key.v1"
        let defaults = UserDefaults.standard
        let existing = defaults.string(forKey: key).flatMap(UUID.init(uuidString:))
        let id = existing ?? UUID()
        if existing == nil { defaults.set(id.uuidString, forKey: key) }
        return id
    }

    static func provisioned(in bundle: Bundle = .main) -> NativeWorkspace? {
        guard let config = configuration(in: bundle) else { return nil }
        return NativeWorkspace(profile: config.data, installation: installationID(), phoneVault: config.phoneVault)
    }

    init?(profile: Data, installation: UUID? = nil, logoutDisk: (any InboxPersistence)? = nil,
          phoneVault: Data? = nil, phoneDiscovery: Bool = false) {
        guard !profile.isEmpty, profile.count <= 16_384,
              let binding = try? JSONDecoder().decode(ProfileAccount.self, from: profile),
              !binding.account.isEmpty, binding.account.utf8.count <= 256 else { return nil }
        self.profile = profile
        self.installation = installation
        self.phoneVault = phoneVault
        self.phoneDiscovery = phoneDiscovery
        let routeCoverage = phoneVault == nil ? nil : DirectPhoneRouteCoverage(profile)
        self.directRouteCoverage = routeCoverage
        self.logoutDisk = logoutDisk
        self.account = binding.account
        self.momentsFeed.reset(for: binding.account)
        self.voiceAnswerConfigured = installation != nil && (phoneVault != nil || !(binding.callRelayEndpoints ?? []).isEmpty)
        let avatarHosts: Set<String> = ["wx.qlogo.cn", "mmhead.c2c.wechat.com", "mmhead.hk.wechat.com", "wework.qpic.cn"]
        if phoneVault != nil {
            // Use the same fixed host groups as the Rust transport. These
            // flags gate display only; each read is independently admitted.
            self.avatarConfigured = routeCoverage?.contains(.avatar) == true
            self.channelsCoverConfigured = routeCoverage?.contains(.channelsCover) == true
        } else {
            self.avatarConfigured = binding.endpoints?.contains {
                avatarHosts.contains($0.host.lowercased()) && $0.address.hasSuffix(":443")
            } == true
            self.channelsCoverConfigured = !(binding.channelsCoverHosts ?? []).isEmpty
        }
    }

    private func newNativeLink() throws -> NativeLink {
        try NativeLink(profile: profile, installation: installation, directVault: phoneVault, discovery: phoneDiscovery)
    }

    private func newFreshNativeLink(lease request: UUID, expectedPhase: NativeConnectionPhase) async throws -> NativeLink? {
        var effectiveProfile = profile
        #if os(iOS)
        if isPhoneDirectSetup, !phoneDiscovery, let currentProfile = DirectPhoneProfile(profile) {
            let refreshed = await Task.detached(priority: .userInitiated) {
                try? currentProfile.refreshAddresses()
            }.value
            guard lease == request, phase == expectedPhase else { return nil }
            guard appInForeground, canAccessPairingData, !Task.isCancelled else {
                retire(as: .idle, keepingMessageInbox: hasRetainedAuthorization)
                return nil
            }
            if let refreshed, refreshed.matchesIdentity(currentProfile) {
                effectiveProfile = refreshed.data
            }
        }
        #endif
        return try NativeLink(profile: effectiveProfile, installation: installation, directVault: phoneVault, discovery: phoneDiscovery)
    }

    private func permitsPairingWiFi(_ scope: NativePairingLAN?) -> Bool {
        guard let scope else { return true }
        #if os(iOS)
        return scope.isOnCurrentWiFi
        #else
        return false
        #endif
    }

    private func operationJournal() throws -> NativeLoginJournal {
        let url = try DiskInbox.appSupport(for: account).url.deletingPathExtension()
            .appendingPathExtension("login-v1.json")
        let disk = DiskInbox(url: url)
        return NativeLoginJournal(slot: url.path, read: { try disk.load() },
                                  write: { try disk.save($0) })
    }

    private func startOperation(_ id: UUID, stage: NativeLoginJournal.Stage) -> Bool {
        guard loginJournal == nil else { return false }
        do {
            let journal = try operationJournal()
            try journal.begin(id, stage: stage)
            loginJournal = journal
            loginStage = stage
            interruptedLogin = false
            return true
        } catch {
            vaultMessage = AppLanguage.text("登录正在进行或登录记录不可用，请稍后重试。")
            return false
        }
    }

    private func advanceOperation(_ stage: NativeLoginJournal.Stage) -> Bool {
        guard let loginJournal else { return false }
        do {
            try loginJournal.advance(stage)
            loginStage = stage
            return true
        } catch {
            connectionDiagnosticCode = "AUTH-OP-STALE"
            retire(as: .failed(AppLanguage.text("登录记录已改变，请重新登录。")))
            return false
        }
    }

    private func finishOperation(_ outcome: NativeLoginJournal.Outcome) {
        guard let journal = loginJournal else { return }
        loginJournal = nil
        loginStage = nil
        do { try journal.finish(outcome) }
        catch { vaultMessage = AppLanguage.text("未能保存登录结果，不会自动重发请求。") }
    }

    private func loginCall(_ input: [String: Any], owner: NativeLink, lease request: UUID,
                           budget: NativeLoginBudget) async throws -> NativeReply? {
        guard current(owner, request) else { return nil }
        let stage: NativeLoginJournal.Stage
        switch input["action"] as? String {
        case "resume": stage = .restore
        case "begin_saved_device": stage = .device
        case "begin": stage = .qr
        default: return nil
        }
        guard advanceOperation(stage) else { return nil }
        let remaining = budget.remainingMilliseconds()
        if remaining > 0 {
            var command = input
            command["login_remaining_ms"] = remaining
            command["login_options"] = budget.options.bridge
            let reply = try await owner.call(command)
            guard current(owner, request) else { return nil }
            if ContinuousClock.now < budget.deadline, reply.error != "expired" { return reply }
        }
        finishOperation(.expired)
        retire(as: .failed(pairingIssue("expired")), keepingMessageInbox: hasRetainedAuthorization)
        return nil
    }

    func loginEntry(_ options: NativeLoginOptions) -> NativeLoginOptions.Entry {
        options.entry(hasSaved: savedOnDevice && logoutRecord == nil && !phoneDiscovery)
    }

    func canStartLogin(_ options: NativeLoginOptions) -> Bool {
        guard options.isValid, appInForeground, canAccessPairingData, !vaultBusy,
              directNetworkAvailable != false || !isPhoneDirectSetup else { return false }
        switch phase {
        case .idle, .failed: break
        default: return false
        }
        switch loginEntry(options) {
        case .restore: return canRestoreFromForeground
        case .savedDevice: return canRequestSavedDeviceApproval
        case .qr: return canRequestPairing
        case .needsLogin: return false
        }
    }

    // Only an explicit foreground action may start a challenge. All branches
    // retain the exact options, deadline and Wi-Fi scope of that action.
    func signIn(_ budget: NativeLoginBudget) async {
        guard canStartLogin(budget.options), !Task.isCancelled else { return }
        let ticket = budget.operation
        let entry = loginEntry(budget.options)
        let stage: NativeLoginJournal.Stage = entry == .restore ? .restore : (entry == .savedDevice ? .device : .qr)
        guard startOperation(ticket, stage: stage) else { return }
        explicitLoginID = ticket
        explicitLoginUntil = budget.deadline
        defer {
            if explicitLoginID == ticket, pairingWindow == nil, phase != .finishing {
                finishOperation(.cancelled)
                explicitLoginUntil = nil
                explicitLoginID = nil
            }
        }
        switch loginEntry(budget.options) {
        case .restore: await resume(userInitiated: true, budget: budget)
        case .savedDevice: await requestSavedDeviceApproval(budget: budget)
        case .qr: await beginQR(budget: budget)
        case .needsLogin: break
        }
    }

    private func beginQR(budget: NativeLoginBudget) async {
        let lan = budget.lan
        guard permitsPairingWiFi(lan) else {
            retire(as: .failed(issue("lan_configuration"))); return
        }
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        connectionDiagnosticCode = nil
        pairingLAN = lan
        pairingLANStatus = nil
        pairingStartedOnPhone = true
        phase = .requesting
        let request = lease
        do {
            guard let owner = try await newFreshNativeLink(lease: request, expectedPhase: .requesting) else { return }
            link = owner
            await requestQR(owner, lease: request, budget: budget, fallback: false)
        } catch {
            if lease == request && phase == .requesting {
                connectionDiagnosticCode = "AUTH-QR-LOCAL"
                retire(as: .failed(AppLanguage.text("无法启动授权连接")))
            }
        }
    }

    private func requestQR(_ owner: NativeLink, lease request: UUID, budget: NativeLoginBudget,
                           fallback: Bool) async {
        guard current(owner, request) else { return }
        guard budget.options.permitsQR else {
            finishOperation(.needsLogin)
            retire(as: .failed(issue("needs_login")), keepingMessageInbox: hasRetainedAuthorization)
            return
        }
        let lan = budget.lan
        let qrRenewals = budget.options.qrRenewals
        guard permitsPairingWiFi(lan) else {
            retire(as: .failed(issue("lan_configuration"))); return
        }
        guard appInForeground, canAccessPairingData, !vaultBusy, !Task.isCancelled,
              !fallback || (isPhoneDirectSetup && !savedOnDevice &&
                  !phoneDiscovery && logoutRecord == nil && directNetworkAvailable != false)
        else { retire(as: .idle); return }
        do {
            // An explicit fresh scan is allowed after logout; neither a
            // continuation nor a saved login may cross the logout fence.
            let blocked = try !phoneDiscovery && logoutJournal().load() != nil
            guard !blocked || (!fallback && !savedOnDevice) else { retire(as: .idle); return }
            let reuse = DirectRestorePolicy.reuseQRContext(saved: savedOnDevice, discovering: phoneDiscovery,
                                                          blockedByLogout: blocked || logoutRecord != nil)
            if fallback {
                pairingUsesSavedDevice = false
                pairingStartedOnPhone = true
                pairingLAN = lan
                pairingLANStatus = nil
                connectionDiagnosticCode = nil
                phase = .requesting
            }
            var input: [String: Any] = ["action": "begin", "qr_refreshes": qrRenewals, "reuse_saved": reuse]
            if let lan { input["lan"] = ["local": lan.local, "scanner": lan.scanner] }
            guard let reply = try await loginCall(input, owner: owner, lease: request, budget: budget) else { return }
            guard current(owner, request), phase == .requesting else { return }
            guard appInForeground, canAccessPairingData, !Task.isCancelled else { retire(as: .idle); return }
            guard permitsPairingWiFi(lan) else {
                retire(as: .failed(issue("lan_configuration"))); return
            }
            guard reply.kind == "challenge", reply.qrRefreshesRemaining == qrRenewals,
                  let bytes = reply.qr, !bytes.isEmpty, bytes.count <= 192 * 1024,
                  let window = NativePairingWindow(scan: reply.qrScanSeconds, approval: reply.qrApprovalSeconds,
                                                   renewals: qrRenewals, budget: budget)
            else {
                if reuse { applyRestoreRecovery(reply.error) }
                connectionDiagnosticCode = Self.diagnosticCode(reply.connectionDiagnosticCode) ?? "AUTH-QR-RESPONSE"
                retire(as: .failed(issue(reply.error))); return
            }
            guard advanceOperation(.waiting) else { return }
            qr = Data(bytes)
            pairingWindow = window
            phase = .waiting
        } catch {
            if current(owner, request) {
                connectionDiagnosticCode = "AUTH-QR-LOCAL"
                retire(as: .failed(AppLanguage.text("无法启动授权连接")))
            }
        }
    }

    private func requestSavedDeviceApproval(budget: NativeLoginBudget) async {
        guard canRequestSavedDeviceApproval, !Task.isCancelled else { return }
        do {
            if let record = try logoutJournal().load() {
                logoutRecord = record
                savedOnDevice = false
                phoneCredentialKnown = true
                needsSavedDeviceApproval = false
                return
            }
        } catch {
            vaultMessage = AppLanguage.text("暂时无法核对退出记录，请稍后重试")
            return
        }
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        connectionDiagnosticCode = nil
        vaultMessage = nil
        phase = .requesting
        let request = lease
        do {
            guard let owner = try await newFreshNativeLink(lease: request, expectedPhase: .requesting) else { return }
            link = owner
            await beginSavedDeviceApproval(owner, lease: request, budget: budget)
        } catch {
            if lease == request && phase == .requesting {
                connectionDiagnosticCode = "AUTH-DEVICE-LOCAL"
                retire(as: .failed(deviceApprovalIssue(nil)))
            }
        }
    }

    private func beginSavedDeviceApproval(_ owner: NativeLink, lease request: UUID,
                                          budget: NativeLoginBudget) async {
        guard current(owner, request), appInForeground, canAccessPairingData,
              offersSavedDeviceApproval, !vaultBusy, !Task.isCancelled else {
            if current(owner, request), phase == .resuming || phase == .requesting { retire(as: .idle) }
            return
        }
        pairingUsesSavedDevice = true
        pairingStartedOnPhone = true
        phase = .requesting
        do {
            guard let reply = try await loginCall(["action": "begin_saved_device"], owner: owner,
                                                  lease: request, budget: budget) else { return }
            guard current(owner, request), appInForeground, canAccessPairingData, !Task.isCancelled else {
                if current(owner, request), phase == .requesting { retire(as: .idle) }
                return
            }
            guard reply.kind == "device_approval", reply.qr == nil,
                  let window = NativePairingWindow(deviceApproval: reply.pairingSeconds, budget: budget) else {
                applyRestoreRecovery(reply.error)
                if DirectRestorePolicy.loginContinuation(error: reply.error, phoneDirect: isPhoneDirectSetup,
                                                         userInitiated: true) == .scan {
                    await requestQR(owner, lease: request, budget: budget, fallback: true)
                    return
                }
                connectionDiagnosticCode = Self.diagnosticCode(reply.connectionDiagnosticCode) ?? "AUTH-DEVICE-REQUEST"
                retire(as: .failed(deviceApprovalIssue(reply.error)))
                return
            }
            guard advanceOperation(.scanned) else { return }
            connectionDiagnosticCode = nil
            pairingWindow = window
            phase = .scanned
        } catch {
            if current(owner, request), phase == .requesting {
                connectionDiagnosticCode = Task.isCancelled ? nil : "AUTH-DEVICE-LOCAL"
                retire(as: Task.isCancelled ? .idle : .failed(deviceApprovalIssue(nil)))
            }
        }
    }

    private static func diagnosticCode(_ value: String?) -> String? {
        guard let value, value.hasPrefix("AUTH-"), (6...44).contains(value.utf8.count),
              value.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { return nil }
        return value
    }

    private func applyRestoreRecovery(_ error: String?) {
        switch DirectRestorePolicy.recovery(for: error, phoneDirect: isPhoneDirectSetup) {
        case .keep: break
        case .confirmOnAnotherDevice:
            miniProgramBindings.invalidate()
            needsSavedDeviceApproval = true
            localInboxOpenTask?.cancel()
            localInboxOpenTask = nil
        case .scan:
            miniProgramBindings.invalidate()
            savedOnDevice = false
            phoneCredentialKnown = true
            needsSavedDeviceApproval = false
            localInboxOpenTask?.cancel()
            localInboxOpenTask = nil
        }
    }

    private func deviceApprovalIssue(_ code: String?) -> String {
        if connectionDiagnosticCode?.hasPrefix("AUTH-DEVICE-ROUTE-") == true {
            return AppLanguage.text("无法准备微信接入地址。确认请求未发出，本机授权已保留。")
        }
        return switch code {
        case "expired": AppLanguage.text("等待确认超时。本机授权已保留，可重新请求。")
        case "rejected", "approval_required", "not_approved":
            AppLanguage.text("微信未完成本次确认。本机授权已保留，可重新请求。")
        case "unsupported_confirmation":
            AppLanguage.text("当前无法完成微信要求的确认。本机授权已保留。")
        case nil: AppLanguage.text("未能发起设备确认，本机授权已保留。")
        default: issue(code)
        }
    }

    private func pairingIssue(_ code: String?) -> String {
        pairingUsesSavedDevice ? deviceApprovalIssue(code) : issue(code)
    }

    func checkApproval() async {
        guard appInForeground, canAccessPairingData, !Task.isCancelled, (phase == .waiting || phase == .scanned),
              !checking, let owner = link, var window = pairingWindow else { return }
        guard permitsPairingWiFi(pairingLAN) else {
            retire(as: .failed(issue("lan_configuration"))); return
        }
        let now = ContinuousClock.now
        guard window.startPoll(at: now) else {
            if window.step(at: now, checking: false) == .expire { retire(as: .failed(pairingIssue("expired"))) }
            return
        }
        pairingWindow = window
        let request = lease
        checking = true
        defer { if current(owner, request) { checking = false } }
        do {
            let reply = try await owner.call(["action": "poll"])
            // A system overlay cancels the view task, not this in-flight
            // Rust request. Reconcile its reply for the exact retained QR.
            // Leaving the page, backgrounding or locking revokes the lease.
            guard current(owner, request), canAccessPairingData,
                  var latest = pairingWindow, latest.id == window.id else { return }
            guard ContinuousClock.now < latest.loginUntil else {
                retire(as: .failed(pairingIssue("expired"))); return
            }
            guard permitsPairingWiFi(pairingLAN) else {
                retire(as: .failed(issue("lan_configuration"))); return
            }
            if reply.kind == "challenge_renewed" {
                guard phase == .waiting, let bytes = reply.qr, !bytes.isEmpty, bytes.count <= 192 * 1024,
                      let next = latest.renewed(scan: reply.qrScanSeconds, approval: reply.qrApprovalSeconds,
                                               remaining: reply.qrRefreshesRemaining), Data(bytes) != qr else {
                    retire(as: .failed(issue("qr_refresh_failed"))); return
                }
                qr = Data(bytes)
                pairingLANStatus = nil
                pairingWindow = next
                return
            }
            let state: NativePairingWindow.Stage
            switch reply.kind {
            case "waiting": state = .waiting
            case "scanned": state = .scanned
            case "approved": state = .approved
            default:
                if reply.error == "transport_unavailable" {
                    latest.transportFailed(at: .now)
                    pairingWindow = latest
                } else {
                    connectionDiagnosticCode = Self.diagnosticCode(reply.connectionDiagnosticCode)
                        ?? (pairingUsesSavedDevice ? "AUTH-DEVICE-POLL" : "AUTH-QR-POLL")
                    retire(as: .failed(pairingIssue(reply.error)))
                }
                return
            }
            guard latest.observe(state, remaining: reply.pairingSeconds, at: .now) else {
                retire(as: .failed(pairingIssue("expired"))); return
            }
            pairingWindow = latest
            pairingLANStatus = reply.lanState
            switch state {
            case .waiting: phase = .waiting
            case .scanned:
                if phase != .scanned, !advanceOperation(.scanned) { return }
                qr = nil; phase = .scanned
            case .approved:
                guard advanceOperation(.verifying) else { return }
                qr = nil; phase = .approved
            }
        } catch {
            if current(owner, request), canAccessPairingData, pairingWindow?.id == window.id {
                retire(as: .failed(AppLanguage.text("无法核对授权结果")))
            }
        }
    }

    var activePairingPollID: UUID? { pairingWindow?.pollingID(whileActive: appInForeground) }

    func followPairing(_ id: UUID) async {
        while appInForeground, canAccessPairingData, !Task.isCancelled,
              let window = pairingWindow, window.id == id {
            switch window.step(at: .now, checking: checking) {
            case .expire: retire(as: .failed(pairingIssue("expired"))); return
            case .poll: await checkApproval()
            case .wait(let deadline):
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            }
        }
    }

    func cancelPairingIfActive() {
        switch phase {
        case .resuming where explicitLoginID != nil:
            retire(as: .idle, keepingMessageInbox: hasRetainedAuthorization)
        case .requesting, .waiting, .scanned, .approved, .finishing:
            retire(as: .idle, keepingMessageInbox: hasRetainedAuthorization)
        default: break
        }
    }

    func finish() async -> NativePairingOpenResult {
        guard !phoneDiscovery, appInForeground, canAccessPairingData, !Task.isCancelled, phase == .approved, !checking,
              let owner = link, let window = pairingWindow else { return .interrupted }
        func reject(_ message: String, accountHint: String? = nil, diagnostic: String? = nil) -> NativePairingOpenResult {
            retire(as: .failed(message))
            return .rejected(message: message, accountHint: accountHint, diagnostic: diagnostic)
        }
        guard permitsPairingWiFi(pairingLAN) else {
            return reject(issue("lan_configuration"))
        }
        guard window.secondsLeft() > 0 else { return reject(pairingIssue("expired")) }
        guard advanceOperation(.verifying) else { return .interrupted }
        let request = lease
        pairingWindow = nil
        pairingStartedOnPhone = false
        pairingLAN = nil
        pairingLANStatus = nil
        phase = .finishing
        do {
            let reply = try await owner.call(["action": "finish"])
            guard current(owner, request) else { return .interrupted }
            guard appInForeground, canAccessPairingData, !Task.isCancelled else {
                retire(as: .idle)
                return .interrupted
            }
            guard reply.kind == "connected", reply.account == account else {
                let error = reply.error ?? (reply.kind == "connected" ? "account_mismatch" : nil)
                let hint = reply.pairedAccountHint.flatMap { DirectPhoneProfile.accountID($0) == $0 ? $0 : nil }
                let diagnostic = reply.pairingDiagnosticCode.flatMap { code -> String? in
                    guard code.hasPrefix("AUTH-"), (6...36).contains(code.utf8.count),
                          code.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 })
                    else { return nil }
                    return code
                }
                if pairingUsesSavedDevice {
                    applyRestoreRecovery(error)
                    connectionDiagnosticCode = diagnostic ?? "AUTH-DEVICE-FINISH"
                }
                return reject(pairingIssue(error), accountHint: error == "account_mismatch" && isPhoneDirectSetup ? hint : nil,
                              diagnostic: diagnostic)
            }
            if pairingUsesSavedDevice || reply.savedLoginUpdated == true {
                // Rust has already replaced the verified record under its
                // compare-and-swap guard. Never issue a second unguarded save.
                needsSavedDeviceApproval = false
                pairingUsesSavedDevice = false
                savedOnDevice = true
                phoneCredentialKnown = true
            } else if isPhoneDirectSetup {
                let saved = await changeRememberedLogin(action: "remember", freshlyPaired: true)
                guard current(owner, request), appInForeground, canAccessPairingData, !Task.isCancelled
                else { return .interrupted }
                if !saved, vaultMessage == nil {
                    vaultMessage = AppLanguage.text("未能保存本机授权")
                }
            }
            renewalEvidence = SessionRenewalEvidence() // fresh interactive authorization
            guard try await openConnectedInbox(owner, request: request, opening: .finishing) else { return .interrupted }
            // Opening the verified inbox does not wait for a potentially
            // long first history sync. Keep that work fenced to this owner.
            Task { [weak self, owner] in
                guard let self, self.current(owner, request), self.appInForeground else { return }
                await self.refresh()
                guard self.current(owner, request), self.appInForeground else { return }
                self.startForegroundReception()
            }
            return inbox?.hasOpenLiveInbox == true ? .opened : .inboxUnavailable
        } catch {
            guard current(owner, request) else { return .interrupted }
            return reject(AppLanguage.text("无法打开账户收件箱"))
        }
    }

    var canRestoreFromForeground: Bool {
        guard appInForeground, canAccessPairingData, savedOnDevice, !vaultBusy, installation != nil,
              logoutRecord == nil, !isPhoneDirectSetup || directNetworkAvailable != false else { return false }
        switch phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    func resume() async {
        await resume(userInitiated: false, budget: NativeLoginBudget())
    }

    private func resume(userInitiated: Bool, budget: NativeLoginBudget) async {
        if userInitiated {
            needsSavedDeviceApproval = false
        }
        guard canRestoreFromForeground, !prefersSavedDeviceApproval, !Task.isCancelled else { return }
        do {
            if let record = try logoutJournal().load() {
                logoutRecord = record
                savedOnDevice = false
                phoneCredentialKnown = true
                return
            }
        } catch {
            vaultMessage = AppLanguage.text("暂时无法核对退出记录，请稍后重试")
            return
        }
        if !userInitiated, !startOperation(budget.operation, stage: .restore) { return }
        retainingMessageInboxForReconnect = canDisplayInboxDuringRestore && accountStore?.hasOpenLiveInbox == true
        phase = .resuming
        vaultMessage = nil
        connectionDiagnosticCode = nil
        #if os(iOS)
        if userInitiated { cancelAutomaticForegroundRestore() }
        directRestorePaused = false
        #endif
        let request = lease
        do {
            guard let owner = try await newFreshNativeLink(lease: request, expectedPhase: .resuming) else { return }
            link = owner
            let input: [String: Any] = ["action": "resume", "cursor": accountStore?.snapshot.cursor ?? []]
            guard let reply = try await loginCall(input, owner: owner, lease: request, budget: budget) else { return }
            guard current(owner, request) else { return }
            guard appInForeground, canAccessPairingData, !Task.isCancelled else {
                retire(as: .idle, keepingMessageInbox: true)
                return
            }
            guard reply.kind == "connected", reply.account == account else {
                applyRestoreRecovery(reply.error)
                switch DirectRestorePolicy.loginContinuation(error: reply.error, phoneDirect: isPhoneDirectSetup,
                                                             userInitiated: userInitiated) {
                case .confirmOnAnotherDevice where offersSavedDeviceApproval && directNetworkAvailable != false && !vaultBusy:
                    await beginSavedDeviceApproval(owner, lease: request, budget: budget)
                    return
                case .scan:
                    await requestQR(owner, lease: request, budget: budget, fallback: true)
                    return
                default: break
                }
                connectionDiagnosticCode = Self.diagnosticCode(reply.connectionDiagnosticCode) ?? "AUTH-RESTORE-RESPONSE"
                let transient = reply.kind != "connected" &&
                    ["rejected", "transport_unavailable"].contains(reply.error ?? "")
                let detail = transient ?
                    AppLanguage.text("暂时无法恢复连接，已保留本机授权，请稍后重试") : issue(reply.error)
                retire(as: .failed(detail), keepingMessageInbox: transient || hasRetainedAuthorization)
                return
            }
            needsSavedDeviceApproval = false
            connectionDiagnosticCode = nil
            guard try await openConnectedInbox(owner, request: request, opening: .resuming,
                                               sessionIssued: reply.sessionRenewed == true) else { return }
            startForegroundReception(catchUpOnReturn: true)
        } catch {
            if lease == request {
                connectionDiagnosticCode = appInForeground && !Task.isCancelled ? "AUTH-RESTORE-LOCAL" : nil
                retire(as: appInForeground && !Task.isCancelled
                    ? .failed(AppLanguage.text("未能恢复连接，已保留本机授权")) : .idle,
                    keepingMessageInbox: true)
            }
        }
    }

    private func openConnectedInbox(_ owner: NativeLink, request: UUID, opening: NativeConnectionPhase,
                                    sessionIssued: Bool = false) async throws -> Bool {
        func permitted() -> Bool {
            current(owner, request) && phase == opening && appInForeground && canAccessPairingData && !Task.isCancelled
        }
        guard permitted() else { return false }
        if accountStore == nil, let pending = localInboxOpenTask {
            if let opened = await pending.value, accountStore == nil {
                accountStore = opened
            }
        }
        guard permitted() else { return false }
        if accountStore == nil {
            let database = try SQLiteInbox.appSupport(for: account)
            guard let opened = await DemoStore.openLiveInbox(account: account, disk: database.legacy,
                                                             sqlite: database, permitted: permitted), permitted() else {
                if current(owner, request), phase == opening { retire(as: .idle) }
                return false
            }
            accountStore = opened
        }
        publishConnectedInbox(sessionIssued: sessionIssued)
        return true
    }

    private func publishConnectedInbox(sessionIssued: Bool = false) {
        finishOperation(.connected)
        inbox = accountStore
        #if os(iOS)
        if let inbox { applyMomentNoticeReads(in: inbox) }
        #endif
        retainingMessageInboxForReconnect = false
        _ = inbox?.settlePendingVoices()
        directSyncUnreachable = false
        if explicitLoginID != nil || sessionIssued {
            markSessionIssued()
        } else {
            ensureSessionRenewalScheduleInitialized()
        }
        explicitLoginID = nil
        explicitLoginUntil = nil
        phase = .connected
        reportInterruptedCallIfNeeded()
        #if os(iOS)
        scheduleRingBackCacheRefresh()
        #endif
        mediaSessionBudget = 64 * MediaDownloadPolicy.mib
        setupMediaMonitor()
    }

    func readRememberedLogin() async {
        if loginJournal == nil, canAccessPairingData,
           let record = try? operationJournal().recover() {
            interruptedLogin = record.outcome == .interrupted
        }
        _ = await changeRememberedLogin(action: "saved_status")
    }

    func rememberLogin() async {
        guard phase == .connected, link != nil else { return }
        _ = await changeRememberedLogin(action: "remember")
    }

    @discardableResult
    func forgetLogin() async -> Bool {
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        let removed = await changeRememberedLogin(action: "forget")
        if removed { clearSessionRenewalSchedule() }
        return removed
    }

    private static func localLogoutJournal(account: String) throws -> AccountLogoutJournal {
        let path = try DiskInbox.appSupport(for: account).url.deletingPathExtension()
            .appendingPathExtension("logout-v1.json")
        return .init(account: account, disk: DiskInbox(url: path))
    }

    private func logoutJournal() throws -> AccountLogoutJournal {
        if let logoutDisk { return .init(account: account, disk: logoutDisk) }
        return try Self.localLogoutJournal(account: account)
    }

    #if os(iOS)
    static func configuredProfileAccount(in bundle: Bundle = .main) -> String? {
        guard let data = configuration(in: bundle)?.data,
              let account = (try? JSONDecoder().decode(ProfileAccount.self, from: data))?.account,
              (1...256).contains(account.utf8.count) else { return nil }
        return account
    }

    static func configuredPhoneAccounts(in bundle: Bundle = .main) -> [DirectPhoneAccountEntry] {
        guard bundledProfile(in: bundle) == nil else { return [] }
        return (try? DirectPhoneRoutes.load().entries) ?? []
    }

    private static func phoneWorkspace(for route: DirectPhoneRoute, installation: UUID) throws -> NativeWorkspace {
        guard let result = NativeWorkspace(profile: route.active.data, installation: installation,
                                           phoneVault: route.vaultBinding.data) else {
            throw DirectPhoneProfile.Issue.invalidProfile
        }
        return result
    }

    static func discoveryWorkspace(_ seed: DirectPhoneProfile) throws -> NativeWorkspace {
        guard bundledProfile(in: .main) == nil, UIApplication.shared.isProtectedDataAvailable,
              let pending = NativeWorkspace(profile: seed.data, installation: installationID(), phoneDiscovery: true) else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        return pending
    }

    func finishFailedDiscovery() {
        guard phoneDiscovery else { return }
        finishOperation(.failed)
        close()
    }

    func finishPhoneDiscovery(replacing current: NativeWorkspace?, permitted: () -> Bool) async throws -> NativeWorkspace {
        guard phoneDiscovery, appInForeground, canAccessPairingData, permitted(), !Task.isCancelled,
              phase == .approved, !checking, let owner = link, let window = pairingWindow,
              let installation, window.secondsLeft() > 0, permitsPairingWiFi(pairingLAN) else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        guard advanceOperation(.verifying) else { throw DirectPhoneProfile.Issue.storageChanged }
        let request = lease
        phase = .finishing
        pairingWindow = nil
        pairingStartedOnPhone = false
        pairingLAN = nil
        pairingLANStatus = nil
        let reply = try await owner.call(["action": "finish"])
        guard self.current(owner, request), appInForeground, canAccessPairingData, permitted(), !Task.isCancelled else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        guard reply.kind == "discovered", let data = reply.pairedProfile,
              let direct = DirectPhoneProfile(data), direct.account == reply.account else {
            throw DirectPhoneProfile.Issue.pairing(issue(reply.error))
        }

        // Admission precedes the only Keychain write. Never accept into an
        // existing account slot, change the selected account on error, or
        // regenerate the device that requested this QR.
        let disk = try DirectPhoneRoutes.appStorage()
        let catalog = try DirectPhoneRoutes.load(from: disk)
        let expected: DirectPhoneRoute?
        if let current {
            guard current.canInstallReplacement else { throw DirectPhoneProfile.Issue.storageChanged }
            expected = try current.currentPhoneRoute(in: catalog)
        } else { expected = nil }
        let route = DirectPhoneRoute(new: direct)
        let updated = try catalog.adding(route, expected: expected)
        let workspace = try Self.phoneWorkspace(for: route, installation: installation)
        let prepared: DemoStore.PreparedLiveInbox?
        if let database = try? SQLiteInbox.appSupport(for: direct.account) {
            prepared = await DemoStore.prepareLiveInbox(account: direct.account, disk: database.legacy, sqlite: database)
        } else { prepared = nil }
        guard self.current(owner, request), phase == .finishing, appInForeground, canAccessPairingData,
              permitted(), !Task.isCancelled, current?.canInstallReplacement ?? true else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        let journal = try workspace.logoutJournal()
        let priorLogout = try journal.load()
        try owner.acceptDiscovered(direct.account)
        do {
            try updated.save(to: disk, replacing: catalog)
            if let priorLogout {
                do {
                    guard try journal.allowNewRecord(after: priorLogout) else {
                        throw DirectPhoneProfile.Issue.storageChanged
                    }
                } catch {
                    try? catalog.save(to: disk, replacing: updated)
                    throw error
                }
            }
        } catch {
            owner.forgetUnpublishedDiscovery()
            throw error
        }
        finishOperation(.connected)
        link = nil // Ownership transfers to the verified account, not a new login.
        workspace.savedOnDevice = true
        workspace.phoneCredentialKnown = true
        workspace.link = owner
        if let prepared {
            workspace.accountStore = DemoStore.openPreparedLiveInbox(prepared)
            workspace.publishConnectedInbox(sessionIssued: true)
        } else {
            workspace.retire(as: .failed(AppLanguage.text("已保存授权，暂时无法打开账户收件箱")))
        }
        return workspace
    }

    func selectPhoneSetup(_ account: String) throws -> NativeWorkspace {
        guard canRemovePhoneSetup, let installation else { throw DirectPhoneProfile.Issue.storageChanged }
        let disk = try DirectPhoneRoutes.appStorage()
        let catalog = try DirectPhoneRoutes.load(from: disk)
        let updated = try catalog.selecting(account, expected: currentPhoneRoute(in: catalog))
        guard let selected = updated.active, selected.active.account == account else {
            throw DirectPhoneProfile.Issue.invalidProfile
        }
        let workspace = try Self.phoneWorkspace(for: selected, installation: installation)
        try updated.save(to: disk, replacing: catalog)
        return workspace
    }

    var canRenamePhoneAccount: Bool {
        guard isPhoneDirectSetup, appInForeground, !vaultBusy,
              UIApplication.shared.isProtectedDataAvailable else { return false }
        switch phase {
        case .idle, .failed, .connected: return true
        default: return false
        }
    }

    func renamePhoneAccount(_ entry: DirectPhoneAccountEntry, to alias: String) throws -> [DirectPhoneAccountEntry] {
        guard canRenamePhoneAccount else { throw DirectPhoneProfile.Issue.storageChanged }
        let disk = try DirectPhoneRoutes.appStorage()
        let catalog = try DirectPhoneRoutes.load(from: disk)
        _ = try currentPhoneRoute(in: catalog)
        let renamed = try catalog.renaming(entry, to: alias)
        if renamed != catalog { try renamed.save(to: disk, replacing: catalog) }
        return renamed.entries
    }

    var canRemovePhoneSetup: Bool { appInForeground && canInstallReplacement }

    private var canInstallReplacement: Bool {
        guard isPhoneDirectSetup, link == nil, !vaultBusy,
              UIApplication.shared.isProtectedDataAvailable else { return false }
        switch phase { case .idle, .failed: return true; default: return false }
    }

    private func currentPhoneRoute(in catalog: DirectPhoneRoutes) throws -> DirectPhoneRoute {
        guard let saved = catalog.active, saved.active.data == profile, saved.vaultBinding.data == phoneVault
        else { throw DirectPhoneProfile.Issue.storageChanged }
        return saved
    }

    /// DNS preparation is off the UI thread. Commit only while the exact
    /// disconnected foreground owner and original saved route still match.
    func refreshPhoneSetup() async throws -> NativeWorkspace? {
        try await updatePhoneRoute { try $0.refreshAddresses() }
    }

    func probePhoneRoutes() async throws -> DirectRouteProbe {
        guard canRemovePhoneSetup, !Task.isCancelled else { throw DirectPhoneProfile.Issue.storageChanged }
        let stored = try currentPhoneRoute(in: DirectPhoneRoutes.load(from: DirectPhoneRoutes.appStorage()))
        let request = lease
        vaultBusy = true
        defer { if request == lease { vaultBusy = false } }
        let result = try await Task.detached { try DirectRouteProbe.check(profile: stored.active.data) }.value
        guard lease == request, appInForeground, link == nil, !Task.isCancelled,
              UIApplication.shared.isProtectedDataAvailable
        else { throw DirectPhoneProfile.Issue.storageChanged }
        let current = try currentPhoneRoute(in: DirectPhoneRoutes.load(from: DirectPhoneRoutes.appStorage()))
        guard current == stored else { throw DirectPhoneProfile.Issue.storageChanged }
        return result
    }

    private func updatePhoneRoute(_ transform: @escaping @Sendable (DirectPhoneProfile) throws -> DirectPhoneProfile) async throws -> NativeWorkspace? {
        guard canRemovePhoneSetup, let installation else { throw DirectPhoneProfile.Issue.storageChanged }
        let disk = try DirectPhoneRoutes.appStorage()
        let original = try currentPhoneRoute(in: DirectPhoneRoutes.load(from: disk))
        let request = lease
        vaultBusy = true
        defer { if request == lease { vaultBusy = false } }
        let pins = try await Task.detached(priority: .userInitiated) { try transform(original.active) }.value
        guard lease == request, appInForeground, link == nil, !Task.isCancelled,
              UIApplication.shared.isProtectedDataAvailable
        else { throw DirectPhoneProfile.Issue.storageChanged }
        let catalog = try DirectPhoneRoutes.load(from: disk)
        guard try currentPhoneRoute(in: catalog) == original else { throw DirectPhoneProfile.Issue.storageChanged }
        let replacement = try original.updating(pins)
        if replacement == original { return nil }
        let next = try Self.phoneWorkspace(for: replacement, installation: installation)
        try catalog.replacing(replacement, expected: original).save(to: disk, replacing: catalog)
        return next
    }

    /// No service request. Verify deletion of the exact local vault before
    /// discarding the profile bytes that identify its slot.
    func removePhoneSetup() async -> Bool {
        guard canRemovePhoneSetup, installation != nil else { return false }
        let request = lease
        vaultBusy = true
        defer { if request == lease { vaultBusy = false } }
        do {
            let disk = try DirectPhoneRoutes.appStorage()
            let original = try currentPhoneRoute(in: DirectPhoneRoutes.load(from: disk))
            let owner = try newNativeLink()
            let reply = try await owner.call(["action": "forget"])
            guard lease == request, appInForeground, !Task.isCancelled, reply.kind == "not_saved" else { return false }
            savedOnDevice = false
            clearSessionRenewalSchedule()
            let catalog = try DirectPhoneRoutes.load(from: disk)
            try catalog.removing(expected: original).save(to: disk, replacing: catalog)
            return true
        } catch { return false }
    }

    func foregroundInboxScope(store: DemoStore) -> UUID? {
        guard appInForeground else { return nil }
        return connectedInboxLease(store: store)
    }

    func connectedInboxLease(store: DemoStore) -> UUID? {
        #if os(iOS)
        guard parkedSessionLease == nil else { return nil }
        #endif
        guard phase == .connected, link != nil, inbox === store, store.hasOpenLiveInbox else { return nil }
        return lease
    }

    func submitInteractiveTaskText(_ intent: TextSubmission, scope: UUID, store: DemoStore,
                                    permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitText(intent, authorized: { self.foregroundInboxScope(store: store) == scope && permitted() })
    }

    func submitForward(_ intent: TextSubmission, combined: Bool, review: MessageForwardReview,
                       scope: UUID, store: DemoStore, permitted: () -> Bool) async -> TextSubmissionOutcome {
        let authorized = { self.foregroundInboxScope(store: store) == scope && store.ownsForwardHandoff(intent, review: review) }
        guard authorized(), permitted(), intent.delivery.forwardBatch?.combinedCard == combined else { return .notSubmitted }
        let card = intent.delivery.forwardBatch?.card
        if !combined && card == nil {
            await yieldAutomaticMedia()
            guard permitsOrdinaryMessage(to:intent.confirmedRecipient), store.canMessageIdentity(intent.confirmedRecipient),
                  let stamp=intent.delivery.forwardBatch, authorized(), permitted(), !Task.isCancelled,
                  let owner=link, canAccessPairingData, receptionGeneration != 0 else { return .notSubmitted }
            var draft:[String:Any]=["account":account,"source":review.source,"recipient":intent.delivery.recipient,
                "confirmed_recipient":intent.confirmedRecipient,"client_id":intent.delivery.clientID,"created_at":intent.delivery.createdAt,
                "operation":intent.delivery.operation,"body":intent.body,"part":stamp.part,"count":stamp.count]
            if review.note.isEmpty || stamp.part != review.count-1 {
                guard review.mode == .separate, review.items.indices.contains(stamp.part) else {return .notSubmitted}
                draft["source_id"] = review.items[stamp.part].key.serverOrLocalID
            }
            return await submitForwardControl(action:"send_forward_text",draft:draft,limit:400*1024,
                generation:receptionGeneration,owner:owner,scope:scope,authorized:{authorized() && permitted()})
        }
        guard let part = intent.delivery.forwardBatch?.part, combined || review.items.indices.contains(part) else { return .notSubmitted }
        let items = combined ? review.items : [review.items[part]]
        guard let owner = link, canAccessPairingData, receptionGeneration != 0, !Task.isCancelled else { return .notSubmitted }
        let generation = receptionGeneration
        let draft: [String: Any] = ["account": account, "source": review.source, "recipient": review.recipient,
            "copy_wecom_media": combined && items.contains(where: { $0.media != nil }),
            "operation": intent.delivery.operation, "created_at": intent.delivery.createdAt,
            "title": combined ? review.title : "转发", "items": items.map(\.wire)]
        return await submitForwardControl(action:combined ? "send_combined_forward" : (card == .record ? "send_saved_record_forward" : (card == .rich ? "send_saved_rich_forward" : "send_saved_card_forward")),
            draft:draft,limit:combined ? 3*1024*1024 : (card == .record ? 1024*1024 : (card == .rich ? 768*1024 : 64*1024)),generation:generation,owner:owner,scope:scope,authorized:{authorized() && permitted()})
    }
    private func submitForwardControl(action:String,draft:[String:Any],limit:Int,generation:UInt64,owner:NativeLink,
                                      scope:UUID,authorized:()->Bool) async -> TextSubmissionOutcome {
        do {
            let request:[String:Any] = ["action":action,"generation":generation,"draft":draft]
            guard let bytes = try? JSONSerialization.data(withJSONObject:request), bytes.count <= limit,
                  authorized(), !Task.isCancelled else {return .notSubmitted}
            let reply = try await owner.callSerializedControl(bytes)
            guard acceptsRead(reply, owner: owner, request: scope), receiving(owner, scope, generation) else { return .needsReview }
            switch reply.kind {
            case "combined_forward_accepted":
                guard let id = reply.serverID, TextDelivery.validServerID(id) else { return .needsReview }
                if (action == "send_combined_forward" || action == "send_saved_record_forward"),
                   let digest = reply.historyDigest, AttachedFile.validDigest(digest) {
                    return .acceptedHistory(id, digest)
                }
                return .accepted(id)
            case "combined_forward_rejected": return .rejected
            case "combined_forward_not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func interactiveSendScope(store: DemoStore) -> UUID? {
        guard !syncing, !scheduledRenewalRunning, activeScopedSends == 0, !workingContactEdit,
              voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil else { return nil }
        return foregroundInboxScope(store: store)
    }

    func submitForegroundReply(_ body: String, review: ForegroundReplyReview,
                               scope: UUID, in store: DemoStore) async -> DeliveryPhase? {
        let admitted = {
            UIApplication.shared.isProtectedDataAvailable && self.interactiveSendScope(store: store) == scope
        }
        let driver = ForegroundReplyDriver(account: account) { intent in
            await self.submitText(intent, authorized: { admitted() && store.ownsForegroundReply(intent, review: review) })
        }
        return await store.submitForegroundReply(body, review: review, using: driver, permitted: admitted)
    }

    #endif

    var canLogout: Bool {
        appInForeground && phase == .connected && !syncing && !scheduledRenewalRunning && activeScopedSends == 0 &&
            !vaultBusy && !updatingContactChanges
    }

    func logoutSelection() -> UUID? { canLogout ? lease : nil }

    func localLogout(confirmedAccount: String, selection: UUID) {
        guard confirmedAccount == account, selection == lease, canLogout else { return }
        inhibitRestoration()
    }

    private func inhibitRestoration() {
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        directRestorePaused = true
        #endif
        do {
            logoutRecord = try logoutJournal().signOutLocally(retained: savedOnDevice)
            savedOnDevice = false
            clearSessionRenewalSchedule()
            phoneCredentialKnown = true
            needsSavedDeviceApproval = false
            localInboxOpenTask?.cancel()
            localInboxOpenTask = nil
            miniProgramBindings.invalidate()
            retire(as: .idle)
        } catch {
            vaultMessage = AppLanguage.text("无法保存退出记录，未向微信发送请求")
            if phase == .resuming {
                needsSavedDeviceApproval = true
                retire(as: .failed(AppLanguage.text("登录记录已改变，请重新登录。")))
            }
        }
    }

    func logout(confirmedAccount: String, selection: UUID) async {
        guard confirmedAccount == account, selection == lease, canLogout, let owner = link else { return }
        let journal: AccountLogoutJournal
        let intent: AccountLogoutJournal.Record
        do {
            journal = try logoutJournal()
            // A restart after this commit cannot resume the prior login, no
            // matter whether the server hears the following request.
            intent = try journal.begin()
        } catch {
            vaultMessage = AppLanguage.text("无法保存退出记录，未向微信发送请求")
            return
        }
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        localInboxOpenTask?.cancel()
        localInboxOpenTask = nil
        let request = lease
        logoutRecord = intent
        savedOnDevice = false
        clearSessionRenewalSchedule()
        vaultMessage = nil
        phase = .loggingOut
        stopMediaMonitor()
        resetAutomaticMedia()
        #if os(iOS)
        TingAudioPlayerController.shared.handleWorkspaceRetired(self)
        MusicCardAudioPlayer.shared.stop()
        #endif
        stopForegroundReception()
        inbox?.clearAttachmentDrafts()
        inbox = nil
        let reply = try? await owner.call(["action": "logout", "account": account,
                                          "operation": intent.operation.uuidString.lowercased()])
        // A verified receipt is useful even if the session UI closed while
        // the network was in flight. The journal rejects late/foreign IDs.
        if let recorded = try? journal.settle(intent, reply: reply?.kind == "logout" ? reply?.logout : nil) {
            logoutRecord = recorded
        }
        if current(owner, request) {
            retire(as: .idle)
        }
    }

    private func changeRememberedLogin(action: String, freshlyPaired: Bool = false) async -> Bool {
        guard !vaultBusy, installation != nil, canAccessPairingData else { return false }
        switch phase {
        case .idle, .failed, .connected: break
        case .finishing where freshlyPaired && action == "remember" && link != nil: break
        default: return false
        }
        let request = lease
        vaultBusy = true
        if action != "saved_status" { vaultMessage = nil }
        defer {
            if request == lease {
                vaultBusy = false
                #if os(iOS)
                startAutomaticForegroundRestoreIfReady()
                #endif
            }
        }
        do {
            let journal = try logoutJournal()
            let blocked = try journal.load()
            logoutRecord = blocked
            if blocked != nil {
                savedOnDevice = false
                phoneCredentialKnown = true
                if action == "saved_status" { return true }
            }
            let owner = try link ?? newNativeLink()
            let reply = try await owner.call(["action": action])
            guard lease == request, !Task.isCancelled else { return false }
            switch reply.kind {
            case "saved":
                guard action != "forget" else { return false }
                if let blocked {
                    // Restore is impossible with the fence set, so this
                    // connected owner was freshly approved via the QR flow.
                    guard action == "remember", phase == .connected || freshlyPaired else { return false }
                    guard try journal.allowNewRecord(after: blocked) else { return false }
                    logoutRecord = nil
                }
                savedOnDevice = true
                if freshlyPaired { needsSavedDeviceApproval = false }
                phoneCredentialKnown = true
                ensureLocalInboxOpen()
                return true
            case "not_saved":
                needsSavedDeviceApproval = false
                savedOnDevice = false
                phoneCredentialKnown = true
                localInboxOpenTask?.cancel()
                localInboxOpenTask = nil
                if let blocked, action == "forget" {
                    let record = try journal.markCredentialsCleared(for: blocked)
                    logoutRecord = record ?? blocked
                    return record?.credentialsCleared == true
                }
                return true
            default:
                if action == "saved_status" { applyRestoreRecovery(reply.error) }
                if action != "saved_status" || isPhoneDirectSetup { vaultMessage = issue(reply.error) }
                return false
            }
        } catch {
            if lease == request {
                vaultMessage = AppLanguage.text("本机授权记录暂不可用")
            }
            return false
        }
    }

    #if os(iOS)
    func enteredBackground() {
        // A displayed ordinary QR is not an authenticated session. Keep the
        // same in-memory attempt; the inactive scene cannot start a new poll.
        if canSuspendDisplayedPairing || parkedSessionLease != nil { return }
        if passivePhoneReceive {
            backgroundReceiveSince = .now
            inbox?.clearNotificationReaders()
            inbox?.clearAttachmentDrafts()
            inbox?.clearVoiceRetryAudio()
            receptionWake?.signal()
            return
        }
        if let id = backgroundPictureInPictureCallID, voiceDisplay?.id == id,
           UIApplication.shared.isProtectedDataAvailable,
           systemPictureInPicture?.hasSystemWindow == true || voiceDisplay?.video == false {
            return
        }
        if isPhoneDirectSetup, phase == .connected, UIApplication.shared.isProtectedDataAvailable,
           logoutRecord == nil, !vaultBusy, !scheduledRenewalRunning, activeScopedSends == 0, !workingContactEdit, diskFileSignal == nil,
           let owner = link, owner.setSceneParked(true) {
            // Keep the authenticated owner, never its old UI or push permits.
            lease = UUID()
            parkedSessionLease = lease
            syncing = false
            inbox?.clearAttachmentDrafts()
            inbox?.clearVoiceRetryAudio()
            return
        }
        retire(as: .idle, keepingMessageInbox: phase == .connected || retainingMessageInboxForReconnect)
    }

    private func resumeParkedSession(_ owner: NativeLink, lease request: UUID) {
        Task { [weak self, owner] in
            // Older calls on this queue must finish or see paused admission
            // before the same handle is reopened to a fresh foreground scope.
            await owner.waitForSceneQueue()
            guard let self, self.appInForeground, self.parkedSessionLease == request,
                  self.link === owner, self.lease == request else { return }
            let resumed = UIApplication.shared.isProtectedDataAvailable && owner.setSceneParked(false)
            self.parkedSessionLease = nil
            if resumed { self.foregroundReturnRestore.clear() }
            else { self.retire(as: .idle, keepingMessageInbox: true) }
            self.activateForeground(catchUpOnReturn: resumed)
        }
    }

    private var mayAutomaticallyRestore: Bool {
        guard isPhoneDirectSetup, appInForeground, canAccessPairingData, installation != nil,
              logoutRecord == nil, !prefersSavedDeviceApproval, !directRestorePaused else { return false }
        switch phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    private func startAutomaticForegroundRestoreIfReady() {
        guard isPhoneDirectSetup, appInForeground, canAccessPairingData, foregroundRestoreTask == nil,
              foregroundReturnRestore.claim(permitted: mayAutomaticallyRestore,
                                            blockedByLocalWork: phase == .closing || vaultBusy) else { return }
        let request = lease, id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.foregroundRestoreTask?.id == id {
                    self.foregroundRestoreTask = nil
                    self.startAutomaticForegroundRestoreIfReady()
                }
            }
            guard !Task.isCancelled, self.foregroundRestoreTask?.id == id,
                  self.lease == request, self.mayAutomaticallyRestore,
                  (try? self.currentPhoneRoute(in: DirectPhoneRoutes.load())) != nil else { return }
            await self.readRememberedLogin()
            guard !Task.isCancelled, self.foregroundRestoreTask?.id == id, self.lease == request,
                  self.mayAutomaticallyRestore, self.canRestoreFromForeground,
                  (try? self.currentPhoneRoute(in: DirectPhoneRoutes.load())) != nil else { return }
            await self.resume()
        }
        foregroundRestoreTask = (id, task)
    }

    func protectedDataDidUnlock() {
        lockedBackgroundHintOnly = false
        if passivePhoneReceive && !appInForeground && phase == .connected {
            if pendingUnlockSync {
                receptionWake?.signal()
            }
            return
        }
        guard appInForeground else { return }
        foregroundReturnRestore.foreground()
        startAutomaticForegroundRestoreIfReady()
    }

    func refreshBackgroundAudioKeepAlive() {
        guard isPhoneDirectSetup, !appInForeground, passivePhoneReceive,
              phase == .connected, logoutRecord == nil, voiceDisplay == nil,
              parkedSessionLease == nil, backgroundKeepAliveEnabled else {
            backgroundAudioKeepAlive.stop()
            return
        }
        if backgroundKeepAlivePauseInLowPower && ProcessInfo.processInfo.isLowPowerModeEnabled {
            backgroundAudioKeepAlive.stop()
            return
        }
        if ProcessInfo.processInfo.thermalState == .critical {
            backgroundAudioKeepAlive.stop()
            return
        }
        backgroundAudioKeepAlive.startIfEligible(lowPowerAware: backgroundKeepAlivePauseInLowPower)
    }

    private func monitorDirectPath() {
        guard isPhoneDirectSetup, appInForeground, directPathMonitor == nil else { return }
        let token = UUID()
        directPathToken = token
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map(\.name).sorted() + ["v4:\(path.supportsIPv4)", "v6:\(path.supportsIPv6)"]
            Task { @MainActor [weak self] in
                guard let self, self.directPathToken == token, self.appInForeground else { return }
                let recovered = self.directNetworkAvailable == false && available
                let changed = available && self.directPathInterfaces.map { $0 != interfaces } == true
                self.directNetworkAvailable = available
                self.directPathInterfaces = available ? interfaces : nil
                self.link?.setPushNetworkPath(available, generation: self.receptionGeneration)
                if self.phase == .connected, self.voiceDisplay == nil,
                   !available || recovered || changed {
                    self.noteMediaCatchUpBoundary()
                    self.stopForegroundReception()
                    if available {
                        self.directSyncUnreachable = true
                        self.startForegroundReception(catchUpOnReturn: true)
                    }
                }
                if recovered || changed {
                    self.receptionWake?.signal()
                    self.foregroundReturnRestore.foreground()
                    self.startAutomaticForegroundRestoreIfReady()
                }
            }
        }
        directPathMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "xiaomei.direct-network"))
    }

    private func stopDirectPathMonitor() {
        directPathToken = UUID()
        directPathMonitor?.cancel()
        directPathMonitor = nil
        if isPhoneDirectSetup {
            link?.setPushNetworkPath(nil, generation: receptionGeneration)
        }
    }

    private func cancelAutomaticForegroundRestore() {
        foregroundReturnRestore.clear()
        foregroundRestoreTask?.task.cancel()
        foregroundRestoreTask = nil
    }
    #endif

    var canAccessPairingData: Bool {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    private var canSuspendDisplayedPairing: Bool {
        guard link != nil, let pairingWindow,
              phase == .waiting || phase == .scanned || phase == .approved else { return false }
        return pairingWindow.canPauseForSceneSuspension(
            startedOnPhone: pairingStartedOnPhone, unlocked: canAccessPairingData, allowsLAN: pairingLAN != nil
        )
    }

    func setForeground(_ visible: Bool, suspendingScene: Bool = false) {
        #if os(iOS)
        if visible { callMicAllowed = AVAudioApplication.shared.recordPermission == .granted }
        if visible { callCameraAllowed = AVCaptureDevice.authorizationStatus(for: .video) == .authorized }
        #endif
        guard appInForeground != visible else { return }
        appInForeground = visible
        foregroundStartedAt = visible ? .now : nil
        foregroundNoticeDrain = .init()
        receptionSceneEpoch = UUID()
        if visible {
            #if os(iOS)
            backgroundAudioKeepAlive.stop()
            lockedBackgroundHintOnly = false
            pendingUnlockSync = false
            lastLockedHintNoticeAt = nil
            #endif
            if passivePhoneReceive {
                if canAccessPairingData, phase == .connected, logoutRecord == nil, !vaultBusy,
                   receptionTask != nil, receptionWake != nil,
                   link?.resumePassivePush(receptionGeneration) == true {
                    passivePhoneReceive = false
                    backgroundReceiveSince = nil
                    catchUpOnReusedLinkAt = .now
                    if let owner = link {
                        restoreMiniProgramPackages(owner, request: lease, generation: receptionGeneration)
                    }
                    activateForeground()
                    receptionWake?.signal()
                } else {
                    stopForegroundReception()
                    activateForeground(catchUpOnReturn: true)
                }
                return
            }
            #if os(iOS)
            if backgroundPictureInPictureCallID != nil, voiceDisplay?.video == true {
                callVideoReceiver?.clearInline()
                callHasPicture = false
                resumeInlineVideo = true
            }
            pictureInPictureReturn?.cancel()
            pictureInPictureReturn = nil
            backgroundPictureInPictureCallID = nil
            if let request = parkedSessionLease, let owner = link {
                resumeParkedSession(owner, lease: request)
                return
            }
            #endif
            activateForeground()
        } else {
            if phase == .connected { noteMediaCatchUpBoundary() }
            #if os(iOS)
            stopForegroundRinging()
            stopDirectPathMonitor()
            foregroundReturnRestore.clear()
            let wasRestoring = phase == .resuming
            foregroundRestoreTask?.task.cancel()
            foregroundRestoreTask = nil
            if wasRestoring { retire(as: .idle, keepingMessageInbox: true); return }
            #endif
            stopMediaMonitor()
            pauseAutomaticMediaForBackground()
            if !suspendingScene || !canSuspendDisplayedPairing {
                cancelPairingIfActive()
            }
            if phase == .loggingOut { retire(as: .idle) }
            else {
                #if os(iOS)
                if suspendingScene, suspendForCallMedia() { return }
                if suspendingScene, isPhoneDirectSetup, phase == .connected, canAccessPairingData,
                   logoutRecord == nil, !vaultBusy, activeScopedSends == 0, !workingContactEdit,
                   diskFileSignal == nil, voiceDisplay == nil, receptionTask != nil,
                   link?.enterPassivePush(receptionGeneration, allowReconnect: backgroundKeepAliveEnabled) == true {
                    passivePhoneReceive = true
                    lockedBackgroundHintOnly = false
                    lockedBackgroundAlertsAllowed = inbox?.foregroundChatAlertsEnabled ?? false
                    lockedBackgroundSoundAllowed = inbox?.foregroundChatSoundEnabled ?? false
                    pendingUnlockSync = false
                    dismissForegroundChatNotice()
                    if backgroundKeepAliveEnabled {
                        backgroundAudioKeepAlive.startIfEligible(lowPowerAware: backgroundKeepAlivePauseInLowPower)
                    }
                    receptionWake?.signal()
                    return
                }
                #endif
                stopForegroundReception()
            }
        }
    }

    func ensureLocalInboxOpen() {
        guard accountStore == nil, localInboxOpenTask == nil, hasRetainedAuthorization,
              let database = try? SQLiteInbox.appSupport(for: account) else { return }
        let targetAccount = account
        localInboxOpenTask = Task { [weak self] in
            let opened = await DemoStore.openLiveInbox(
                account: targetAccount,
                disk: database.legacy,
                sqlite: database,
                permitted: { [weak self] in
                    guard let self else { return false }
                    return self.hasRetainedAuthorization && !Task.isCancelled
                }
            )
            guard let self else { return nil }
            self.localInboxOpenTask = nil
            if let opened, self.accountStore == nil, self.hasRetainedAuthorization {
                self.accountStore = opened
            }
            return opened
        }
    }

    private func activateForeground(catchUpOnReturn: Bool = false) {
        ensureLocalInboxOpen()
        if accountStore?.snapshot.account == account { accountStore?.resumeMediaCleanup() }
        setupMediaMonitor()
        startAutomaticMediaIfAllowed()
        startForegroundReception(catchUpOnReturn: catchUpOnReturn)
        #if os(iOS)
        monitorDirectPath()
        foregroundReturnRestore.foreground()
        startAutomaticForegroundRestoreIfReady()
        #endif
    }

    func endRejectedConnection(_ error: String?, source: String = #function) {
        if error == "account_mismatch" { miniProgramBindings.invalidate() }
        #if os(iOS)
        if isPhoneDirectSetup, error == "approval_required", savedOnDevice, logoutRecord == nil {
            guard phase == .connected, let owner = link, appInForeground, canAccessPairingData else { return }
            guard renewalEvidence.claim(source) else {
                // The same service rejected a renewed authorization before
                // proving it usable. No additional request and no remote logout.
                inhibitRestoration()
                return
            }
            guard startOperation(UUID(), stage: .renewal) else {
                _ = renewalEvidence.resolve(nil, source: source)
                retire(as: .failed(AppLanguage.text("登录记录已改变，请重新登录。")))
                return
            }
            let ticket = lease
            phase = .resuming
            stopForegroundReception()
            Task { [weak self, owner] in
                guard let self, self.current(owner, ticket), self.phase == .resuming else { return }
                let reply = try? await owner.call(["action": "renew_rejected", "account": self.account])
                guard self.current(owner, ticket), self.phase == .resuming else { return }
                let result = reply?.kind == "renewal" && reply?.account == self.account ? reply?.renewalResult : nil
                switch result {
                case "accepted":
                    self.connectionDiagnosticCode = nil
                    self.markSessionIssued()
                case "unchanged": self.connectionDiagnosticCode = "AUTH-RENEW-UNCHANGED"
                case "rejected": self.connectionDiagnosticCode = "AUTH-RENEW-REJECTED"
                case "failed": self.connectionDiagnosticCode = "AUTH-RENEW-FAILED"
                case "stale": self.connectionDiagnosticCode = "AUTH-RENEW-STALE"
                case "not_submitted": self.connectionDiagnosticCode = "AUTH-RENEW-NOT-SUBMITTED"
                default: self.connectionDiagnosticCode = "AUTH-RENEW-UNCONFIRMED"
                }
                switch self.renewalEvidence.resolve(result, source: source) {
                case .reconnect:
                    self.finishOperation(.renewed)
                    self.foregroundReturnRestore.foreground()
                    self.retire(as: .failed(AppLanguage.text("正在重连")), keepingMessageInbox: true)
                case .requireLogin:
                    self.finishOperation(result == "rejected" ? .rejected : (result == "unchanged" ? .unchanged : .failed))
                    self.inhibitRestoration()
                case .stop:
                    self.finishOperation(result == "stale" ? .stale : .notSubmitted)
                    self.retire(as: .failed(AppLanguage.text("微信会话暂不可用，已保留本机授权")), keepingMessageInbox: true)
                }
            }
            return
        }
        #endif
        retire(as: .failed(issue(error)), keepingMessageInbox: hasRetainedAuthorization)
    }

    func loadSessionRenewalSchedule() -> SessionRenewalSchedule? {
        guard !account.isEmpty,
              let data = UserDefaults.standard.data(forKey: "xiaomei.session-renewal.v1.\(account)") else {
            return nil
        }
        return try? JSONDecoder().decode(SessionRenewalSchedule.self, from: data)
    }

    func saveSessionRenewalSchedule(_ schedule: SessionRenewalSchedule) {
        guard !account.isEmpty, let data = try? JSONEncoder().encode(schedule) else { return }
        UserDefaults.standard.set(data, forKey: "xiaomei.session-renewal.v1.\(account)")
    }

    func markSessionIssued(at now: Date = .now) {
        saveSessionRenewalSchedule(.issued(at: now.timeIntervalSince1970))
        nextScheduledRenewalCheckAt = nil
    }

    func clearSessionRenewalSchedule() {
        if !account.isEmpty {
            UserDefaults.standard.removeObject(forKey: "xiaomei.session-renewal.v1.\(account)")
        }
        nextScheduledRenewalCheckAt = nil
    }

    func ensureSessionRenewalScheduleInitialized(at now: Date = .now) {
        if loadSessionRenewalSchedule() == nil {
            saveSessionRenewalSchedule(.issued(at: now.timeIntervalSince1970))
        }
    }

    /// Proactive 24-hour session renewal aligned with upstream `session_renewal`.
    /// Runs only when idle so calls, sends, syncs, and media jobs are never interrupted.
    func triggerScheduledSessionRenewalIfDue(owner: NativeLink, request: UUID) -> Bool {
        #if os(iOS)
        guard isPhoneDirectSetup, savedOnDevice, logoutRecord == nil,
              appInForeground, phase == .connected, canAccessPairingData,
              !scheduledRenewalRunning, current(owner, request) else { return false }
        let now = Date.now.timeIntervalSince1970
        guard let schedule = loadSessionRenewalSchedule() else {
            saveSessionRenewalSchedule(.issued(at: now))
            return false
        }
        guard schedule.isDue(at: now) else { return false }
        let isIdle = !syncing && !updatingOpenIMContacts && !syncingMomentsInteractions
            && !syncingClawBot && activeScopedSends == 0 && !workingContactEdit
            && !updatingContactChanges && !updatingDirectoryNames && !vaultBusy
            && !readingForward && diskFileProgress == nil && !cleaningLocalStorage
            && inFlightStickers.isEmpty
            && voiceDisplay == nil && incomingCallNotice == nil && incomingConference == nil
            && automaticMediaTask == nil
        guard isIdle else {
            nextScheduledRenewalCheckAt = .now + .seconds(Int(SessionRenewalSchedule.busyRecheckDelay))
            return false
        }
        scheduledRenewalRunning = true
        nextScheduledRenewalCheckAt = nil
        let renewalLease = request
        stopForegroundReception()
        Task { [weak self, owner] in
            guard let self else { return }
            defer {
                if self.lease == renewalLease || self.current(owner, renewalLease) {
                    self.scheduledRenewalRunning = false
                }
                if self.current(owner, renewalLease), self.phase == .connected,
                   self.appInForeground, self.receptionTask == nil {
                    self.startForegroundReception(catchUpOnReturn: false)
                }
            }
            let reply = try? await owner.call(["action": "renew_scheduled", "account": self.account])
            guard self.current(owner, renewalLease), self.phase == .connected else { return }
            if reply?.kind == "renewal" && reply?.account == self.account && reply?.renewalResult == "accepted" {
                self.markSessionIssued()
                self.renewalEvidence = SessionRenewalEvidence()
            } else {
                var next = self.loadSessionRenewalSchedule() ?? .issued(at: Date.now.timeIntervalSince1970)
                let notSent = reply == nil
                    || reply?.error == "busy"
                    || (reply?.kind == "renewal" && (reply?.renewalResult == "not_submitted" || reply?.renewalResult == "stale"))
                if notSent {
                    next.recordNotSent(at: Date.now.timeIntervalSince1970)
                } else {
                    next.recordFailure(at: Date.now.timeIntervalSince1970)
                }
                self.saveSessionRenewalSchedule(next)
            }
        }
        return true
        #else
        return false
        #endif
    }

    func canSelectArchive(in store: DemoStore) -> Bool {
        guard let owner = link, inbox === store, receptionGeneration != 0 else { return false }
        return receiving(owner, lease, receptionGeneration)
    }

    func localArchive(in store: DemoStore, threads: Set<String>) -> LocalArchiveReader? {
        guard let owner = link, inbox === store else { return nil }
        let request = lease, generation = receptionGeneration
        guard generation != 0, receiving(owner, request, generation) else { return nil }
        return LocalArchiveReader(store: store, threads: threads, observeMedia: { [weak self, weak store] row in
            guard let self, let store else { return .init() }
            return self.localMediaObservation(row, inbox: store)
        }) { [weak self, weak owner, weak store] in
            guard let self, let owner, let store else { return false }
            return self.inbox === store && self.receiving(owner, request, generation)
        }
    }

    func acceptsRead(_ reply: NativeReply, owner: NativeLink, request: UUID, source: String = #function) -> Bool {
        guard current(owner, request), phase == .connected, !Task.isCancelled else { return false }
        if reply.error == "approval_required" || reply.error == "account_mismatch" {
            endRejectedConnection(reply.error, source: source)
            return false
        }
        if reply.error == nil, reply.account == nil || reply.account == account {
            renewalEvidence.accepted(source)
        }
        return true
    }

    var cleaningLocalStorage = false

    func close() {
        #if os(iOS)
        directRestorePaused = true
        cancelAutomaticForegroundRestore()
        #endif
        retire(as: .idle)
    }

    func current(_ owner: NativeLink, _ request: UUID) -> Bool {
        #if os(iOS)
        guard parkedSessionLease == nil else { return false }
        #endif
        return accountSession.owns(owner, lease: request)
    }

    func retire(as next: NativeConnectionPhase, keepingMessageInbox: Bool = false) {
        if loginJournal != nil {
            switch next {
            case .failed(let reason): finishOperation(reason == pairingIssue("expired") ? .expired : .failed)
            default: finishOperation(.cancelled)
            }
        }
        retainingMessageInboxForReconnect = keepingMessageInbox && canDisplayInboxDuringRestore &&
            accountStore?.hasOpenLiveInbox == true
        if !retainingMessageInboxForReconnect {
            miniProgramBindings.invalidate()
            #if os(iOS)
            TingAudioPlayerController.shared.handleWorkspaceRetired(self)
            MusicCardAudioPlayer.shared.stop()
            #endif
        }
        #if os(iOS)
        parkedSessionLease = nil
        #endif
        stopMediaMonitor()
        resetAutomaticMedia()
        diskFileSignal?.cancel()
        diskFileSignal = nil
        diskFileProgress = nil
        completedUploadOffers.removeAll()
        manualDownloadJournal = .init()
        guard phase != .closing else { return }
        #if os(iOS)
        backgroundAudioKeepAlive.stop()
        lockedBackgroundHintOnly = false
        pendingUnlockSync = false
        lastLockedHintNoticeAt = nil
        #endif
        stopForegroundReception()
        scheduledRenewalRunning = false
        nextScheduledRenewalCheckAt = nil
        contactProfileBackfillTask?.cancel()
        contactProfileBackfillTask = nil
        resetRemoteTyping()
        refreshedStickerLibrary = nil
        lease = UUID()
        ownNickname = nil
        displayedNamePeers.removeAll()
        #if os(iOS)
        foregroundChatSoundPacer = .init()
        #endif
        foregroundMessageDiagnostic = nil
        forgetFriendDiscovery()
        forgetRemarkSelection()
        forgetPrivacySelection()
        forgetRemovalSelection()
        forgetGroupManagementSelection()
        forgetThreadPreferenceSelection()
        qr = nil
        pairingWindow = nil
        explicitLoginID = nil
        explicitLoginUntil = nil
        pairingUsesSavedDevice = false
        pairingStartedOnPhone = false
        pairingLAN = nil
        pairingLANStatus = nil
        inbox?.clearAttachmentDrafts()
        inbox?.clearVoiceRetryAudio()
        inbox = nil
        vaultBusy = false
        readingForward = false
        checking = false
        syncing = false
        guard let owner = link else { phase = next; return }
        link = nil
        owner.revoke()
        phase = .closing
        let closingLease = lease
        Task { [weak self, owner] in
            await owner.drain()
            guard let self, self.phase == .closing, self.lease == closingLease else { return }
            if self.retainingMessageInboxForReconnect {
                await self.miniProgramBindings.suspend(owner) { await owner.takeMiniProgram($0) }
            }
            guard self.phase == .closing, self.lease == closingLease else { return }
            self.phase = next
            #if os(iOS)
            self.startAutomaticForegroundRestoreIfReady()
            #endif
        }
    }

    func sendPat(chatID: String, targetUserID: String) async throws -> PatSendReply {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "send_pat",
            "generation": receptionGeneration,
            "chat_username": chatID,
            "patted_username": targetUserID,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            throw NativeIssue.unavailable
        }
        guard reply.kind == "pat_sent", let patReply = reply.patReply else {
            throw NativeIssue.invalidReply
        }
        return patReply
    }

    func recallPat(
        chatID: String,
        serverID: String,
        clientMessageID: String,
        localID: UInt32,
        createdAt: UInt32
    ) async -> RecallOutcome {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { return .notSubmitted }
        let request = lease
        guard let reply = try? await owner.call([
            "action": "recall_pat",
            "generation": receptionGeneration,
            "chat_username": chatID,
            "server_id": serverID,
            "client_message_id": clientMessageID,
            "local_id": localID,
            "created_at": createdAt,
        ]), acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            return .needsReview
        }
        switch reply.kind {
        case "accepted": return .accepted
        case "rejected": return .rejected
        case "not_submitted": return .notSubmitted
        default: return .needsReview
        }
    }

    func sendGroupNote(
        chatID: String,
        title: String,
        entries: [(user: String, time: String, text: String)],
        format: String? = nil,
        extra: String? = nil,
        noteID: String? = nil,
        author: String? = nil
    ) async throws -> GroupNoteSendReply {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        var payload: [String: Any] = [
            "action": "send_group_note",
            "generation": receptionGeneration,
            "chat_username": chatID,
            "title": title,
            "entries": entries.map { [$0.user, $0.time, $0.text] },
        ]
        if let format, !format.isEmpty { payload["format"] = format }
        if let extra, !extra.isEmpty { payload["extra"] = extra }
        if let noteID, !noteID.isEmpty { payload["note_id"] = noteID }
        if let author, !author.isEmpty { payload["author"] = author }
        let reply = try await owner.call(payload)
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            throw NativeIssue.unavailable
        }
        guard reply.kind == "group_note_sent", let noteReply = reply.groupNoteReply else {
            throw NativeIssue.invalidReply
        }
        return noteReply
    }

    func redPacket(_ action: RedPacketAction, message: ChatMessage, store: DemoStore) async throws -> RedPacketReply {
        guard !Task.isCancelled else { throw CancellationError() }
        guard phase == .connected else {
            throw hasRetainedAuthorization ? RedPacketProblem.offline : RedPacketProblem.signedOut
        }
        guard appInForeground, canAccessPairingData, let owner = link,
              receptionGeneration != 0, messageInboxForDisplay === store else { throw RedPacketProblem.offline }
        guard let key = message.applicationMessage?.paymentKey, PaymentUpdate.validKey(key),
              let packet = message.applicationMessage?.paymentCard?.protectedPacket,
              store.matchesRedPacket(message, key: key, packet: packet) else { throw RedPacketProblem.unsupported }
        let request = lease
        let generation = receptionGeneration
        let journal = RedPacketOpenJournal(directory: URL.applicationSupportDirectory
            .appendingPathComponent("RedPacketClaims", isDirectory: true))
        let opening: Bool
        if case .open = action {
            try journal.reserve(key)
            opening = true
        } else {
            opening = false
        }
        let reply = try await owner.call([
            "action": "red_packet", "generation": generation, "account": account,
            "peer": message.threadID, "message_id": message.id, "payment_key": key,
            "packet": packet.base64EncodedString(), "command": action.command
        ])
        guard current(owner, request), !Task.isCancelled else { throw NativeIssue.unavailable }
        let accepted = acceptsRead(reply, owner: owner, request: request)
        if reply.error == "approval_required" || reply.error == "account_mismatch" {
            throw RedPacketProblem.signedOut
        }
        guard accepted, appInForeground, generation == receptionGeneration,
              messageInboxForDisplay === store, store.matchesRedPacket(message, key: key, packet: packet)
        else { throw NativeIssue.unavailable }
        if let error = reply.error {
            let problem = RedPacketProblem(serviceError: error)
            // Once handed off, never offer a retry for an ambiguous write.
            if opening && problem != .signedOut { throw NativeIssue.invalidReply }
            throw problem
        }
        guard reply.kind == "payment_reply", reply.account == account, reply.paymentKey == key,
              var result = reply.redPacketReply else { throw NativeIssue.invalidReply }
        switch result.outcome {
        case .opened, .settled:
            journal.resolve(key)
        case .refused, .realName, .intercepted, .phone, .notSubmitted, .unavailable:
            if opening { journal.resolve(key) }
        case .available, .unknown, .detail: break
        }
        if journal.pending(key), result.outcome != .detail {
            result.outcome = .unknown
        }
        return result
    }

    func transferQuery(peer: String, messageID: String, packet: Data, signingKey: String?) async throws -> (key: String, reply: PaymentServiceReply) {
        var payload: [String: Any] = [
            "action": "transfer_query",
            "generation": receptionGeneration,
            "peer": peer,
            "message_id": messageID,
            "packet": packet.base64EncodedString(),
        ]
        if let signingKey, !signingKey.isEmpty { payload["signing_key"] = signingKey }
        return try await callPaymentRPC(payload)
    }

    func transferAction(peer: String, messageID: String, packet: Data, op: String, signingKey: String?) async throws -> (key: String, reply: PaymentServiceReply) {
        var payload: [String: Any] = [
            "action": "transfer_action",
            "generation": receptionGeneration,
            "peer": peer,
            "message_id": messageID,
            "packet": packet.base64EncodedString(),
            "op": op,
        ]
        if let signingKey, !signingKey.isEmpty { payload["signing_key"] = signingKey }
        return try await callPaymentRPC(payload)
    }

    private func callPaymentRPC(_ payload: [String: Any]) async throws -> (key: String, reply: PaymentServiceReply) {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call(payload)
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            throw NativeIssue.unavailable
        }
        if reply.error == "signing_key_not_configured" {
            throw PaymentRPCError.signingKeyNotConfigured
        }
        if reply.kind == "error", let err = reply.error, !err.isEmpty {
            throw PaymentRPCError.serviceError(err)
        }
        guard reply.kind == "payment_reply", let key = reply.paymentKey, let pay = reply.paymentReply else {
            throw NativeIssue.invalidReply
        }
        return (key, pay)
    }

    func loadForwardedMedia(
        peer: String,
        messageID: String,
        packet: Data,
        itemPath: String,
        thumbnail: Bool
    ) async throws -> (image: UIImage?, data: Data?, fileExt: String?, title: String?) {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.callForwarded([
            "action": "load_forwarded_media",
            "generation": receptionGeneration,
            "peer": peer,
            "message_id": messageID,
            "packet": packet.base64EncodedString(),
            "item_path": itemPath,
            "thumbnail": thumbnail,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            throw NativeIssue.unavailable
        }
        if reply.kind == "error", let err = reply.error, !err.isEmpty {
            throw PaymentRPCError.serviceError(err)
        }
        guard reply.kind == "forwarded_media" else {
            throw NativeIssue.invalidReply
        }
        let img = reply.imagePreview.flatMap { UIImage(data: $0) }
        return (img, reply.mediaBytes, reply.fileExt, reply.title)
    }

    func loadForwardedAvatar(url: String) async throws -> UIImage {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.callForwarded([
            "action": "load_forwarded_avatar",
            "generation": receptionGeneration,
            "url": url,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else {
            throw NativeIssue.unavailable
        }
        guard reply.kind == "forwarded_avatar",
              let data = reply.imagePreview,
              let img = UIImage(data: data) else {
            throw NativeIssue.invalidReply
        }
        return img
    }

    @MainActor
    func applyMomentNoticeReads(in store: DemoStore) {
        guard inbox === store, store.snapshot.account == account,
              !account.isEmpty, momentsFeed.account == account else { return }
        let checkpoint = store.snapshot
        momentsFeed.reconcileRemoteFeedRead(through: checkpoint.momentFeedReadThrough)
        guard checkpoint.momentReadThrough != nil || checkpoint.momentReadReset != nil else { return }
        var current = momentsFeed.interactionsState
        guard current.reconcileRead(through: checkpoint.momentReadThrough, reset: checkpoint.momentReadReset) else { return }
        if MomentsInteractionsLedger(account: account).write(current) { momentsFeed.interactionsState = current }
    }

    @MainActor
    func syncMomentsInteractionsInBackground(notify: Bool) async {
        let owner = account
        guard phase == .connected, !owner.isEmpty, let inbox, let link, inbox.hasOpenLiveInbox,
              appInForeground || passivePhoneReceive, canAccessPairingData else { return }
        guard !syncingMomentsInteractions, !syncing, !updatingOpenIMContacts, !inbox.moreMessagesPending else {
            momentsSyncHinted = true
            return
        }
        syncingMomentsInteractions = true
        defer { syncingMomentsInteractions = false }
        if momentsFeed.account != owner { momentsFeed.reset(for: owner) }
        let request = lease, generation = receptionGeneration, prior = inbox.snapshot.cursor
        let hadSyncKey = !momentsFeed.interactionsState.syncKey.isEmpty
        let reply: MomentsSyncReply
        do {
            // Exactly one 214 read per trigger; its continuation is not a page request.
            reply = try await syncMomentsInteractions(keyBase64: Data(prior).base64EncodedString())
        } catch {
            guard owner == account, request == lease, generation == receptionGeneration else { return }
            momentsFeed.lastMomentsSyncError = (error as? MomentsReadFailure)?.message ?? error.localizedDescription
            return
        }
        guard owner == account, request == lease, generation == receptionGeneration, self.inbox === inbox,
              momentsFeed.account == owner, !Task.isCancelled, inbox.snapshot.cursor == prior,
              !inbox.moreMessagesPending, let key = Data(base64Encoded: reply.nextKey), key.count <= 4096,
              !key.isEmpty || prior.isEmpty else { return }
        if let feed = reply.moments {
            guard feed.account == owner, feed.valid else { return }
        }
        // Reconcile against the latest local read boundary, not the pre-flight copy.
        var current = momentsFeed.interactionsState
        let newlyAdded = current.mergeSync(reply.interactions, owner: owner)
        current.syncKey = reply.nextKey // legacy ledger metadata only, never a request cursor
        current.reconcileRead(through: inbox.snapshot.momentReadThrough, reset: inbox.snapshot.momentReadReset)
        guard inbox.commitMomentsCursor(from: prior, to: Array(key), interactions: current) else {
            momentsFeed.lastMomentsSyncError = AppLanguage.text("朋友圈互动及同步进度未保存，稍后重试。")
            return
        }
        momentsFeed.interactionsState = current
        if let feed = reply.moments {
            momentsFeed.snapshot = momentsFeed.retainingHistory(feed)
            for post in feed.posts where post.publisher != owner {
                momentsFeed.noteFriendFeedPost(createdAt: post.createdAt, author: post.publisher)
            }
        }
        momentsFeed.reconcileRemoteFeedRead(through: inbox.snapshot.momentFeedReadThrough)
        link.updatePushCursor(inbox.snapshot.cursor, generation: generation)
        momentsFeed.lastMomentsSyncError = nil
        if let updatedMoments = reply.moments {
            reconcileMomentsFeedInteractions(updatedMoments.posts, notify: notify)
        }
        #if os(iOS)
        if notify {
            let cutoff = UInt32(max(0, Int(Date().timeIntervalSince1970) - 900))
            let alertable = newlyAdded.filter {
                current.unreadIds.contains($0.id) && $0.fromUsername != owner && (hadSyncKey || $0.createdAt >= cutoff)
            }
            if !alertable.isEmpty {
                deliverMomentsInteractionNotice(alertable)
            }
        }
        #endif
    }

    @MainActor
    func reconcileMomentsFeedInteractions(_ posts: [MomentPost], notify: Bool) {
        let owner = account
        guard !owner.isEmpty, !posts.isEmpty else { return }
        if momentsFeed.account != owner {
            momentsFeed.reset(for: owner)
        }
        let storeLedger = MomentsInteractionsLedger(account: owner)
        var current = momentsFeed.interactionsState
        var existingIds = Set(current.interactions.map(\.id))
        var newlyObserved: [MomentInteraction] = []
        let previousBaseline = current.knownTimelineInteractionIds
        let initialized = current.timelineBaselineInitialized

        for post in posts where post.remoteDeleted != true && post.deleteAccepted != true {
            if post.publisher == owner {
                for person in post.likes where person.username != owner {
                    let tlID = "tl-like-\(post.id)-\(person.username)"
                    if current.knownTimelineInteractionIds.insert(tlID).inserted && initialized && !existingIds.contains(tlID) {
                        let dupFromSync = current.interactions.contains {
                            $0.postId == post.id && $0.action == .like && $0.fromUsername == person.username
                        }
                        if !dupFromSync {
                            existingIds.insert(tlID)
                            newlyObserved.append(MomentInteraction(
                                id: tlID,
                                postId: post.id,
                                fromUsername: person.username,
                                fromNickname: person.nickname,
                                toUsername: owner,
                                toNickname: "",
                                kind: 1,
                                content: "",
                                createdAt: post.createdAt,
                                commentId: nil,
                                replyCommentId: nil,
                                refContent: nil
                            ))
                        }
                    }
                }
            }
            for comment in post.comments where comment.username != owner {
                let involvesMe = post.publisher == owner || comment.replyUsername == owner
                guard involvesMe else { continue }
                let legacyID = comment.id.map(String.init) ?? String(comment.createdAt)
                let cid = comment.id2.map { "wide-\($0)" } ?? legacyID
                let tlID = "tl-cmt-\(post.id)-\(cid)-\(comment.username)"
                // Migrate the old baseline without alerting again on historical comments.
                if comment.id2 != nil,
                   current.knownTimelineInteractionIds.remove("tl-cmt-\(post.id)-\(legacyID)-\(comment.username)") != nil {
                    current.knownTimelineInteractionIds.insert(tlID)
                    continue
                }
                if current.knownTimelineInteractionIds.insert(tlID).inserted && initialized && !existingIds.contains(tlID) {
                    let dupFromSync = current.interactions.contains {
                        guard $0.postId == post.id, $0.action == .comment, $0.fromUsername == comment.username else { return false }
                        if let wide = comment.id2, let seen = $0.commentId2 { return seen == wide }
                        if let id = comment.id, let seen = $0.commentId { return seen == id }
                        return $0.createdAt == comment.createdAt && $0.content == comment.content
                    }
                    if !dupFromSync {
                        existingIds.insert(tlID)
                        newlyObserved.append(MomentInteraction(
                            id: tlID,
                            postId: post.id,
                            fromUsername: comment.username,
                            fromNickname: comment.nickname,
                            toUsername: comment.replyUsername ?? owner,
                            toNickname: "",
                            kind: 2,
                            content: comment.content,
                            createdAt: comment.createdAt,
                            commentId: comment.id,
                            replyCommentId: comment.replyCommentId,
                            refContent: nil,
                            commentId2: comment.id2,
                            replyCommentId2: comment.replyCommentId2
                        ))
                    }
                }
            }
        }

        if !initialized {
            current.timelineBaselineInitialized = true
            guard storeLedger.write(current) else { return }
            momentsFeed.interactionsState = current
            return
        }

        guard !newlyObserved.isEmpty else {
            if current.knownTimelineInteractionIds != previousBaseline, storeLedger.write(current) {
                momentsFeed.interactionsState = current
            }
            return
        }
        for item in newlyObserved {
            current.unreadIds.insert(item.id)
        }
        let sortedNew = newlyObserved.sorted { $0.createdAt > $1.createdAt }
        current.interactions = Array((sortedNew + current.interactions).prefix(300))
        current.reconcileRead(through: inbox?.snapshot.momentReadThrough, reset: inbox?.snapshot.momentReadReset)
        current.unreadIds.formIntersection(current.interactions.map(\.id))
        guard storeLedger.write(current) else { return }
        momentsFeed.interactionsState = current
        #if os(iOS)
        if notify {
            deliverMomentsInteractionNotice(sortedNew.filter { current.unreadIds.contains($0.id) })
        }
        #endif
    }

    func sendTypingIndicator(threadID: String, active: Bool, mode: TypingIndicatorMode) {
        guard phase == .connected, appInForeground, let owner = link, receptionGeneration != 0 else { return }
        guard isTypingSupportedThread(threadID, ownUsername: account) else { return }
        let generation = receptionGeneration
        Task {
            _ = try? await owner.callForwarded([
                "action": "send_typing",
                "generation": generation,
                "thread_id": threadID,
                "active": active,
                "mode": mode.rawValue
            ])
        }
    }

    func remoteTypingMode(for threadID: String) -> TypingIndicatorMode? {
        _ = remoteTypingVersion
        return remoteTyping.activeMode(for: threadID)
    }

    func applyRemoteTyping(_ events: [InboundTypingEvent]) {
        guard !events.isEmpty else { return }
        remoteTyping.apply(events)
        remoteTypingVersion &+= 1
        scheduleRemoteTypingExpiry()
    }

    func clearRemoteTyping(for threadID: String) {
        guard remoteTyping.activeMode(for: threadID) != nil else { return }
        remoteTyping.clear(threadID: threadID)
        remoteTypingVersion &+= 1
        scheduleRemoteTypingExpiry()
    }

    func resetRemoteTyping() {
        remoteTypingExpiry?.cancel()
        remoteTypingExpiry = nil
        remoteTyping.clearAll()
        remoteTypingVersion &+= 1
    }

    private func scheduleRemoteTypingExpiry() {
        remoteTypingExpiry?.cancel()
        remoteTypingExpiry = nil
        guard let next = remoteTyping.nextExpiry() else { return }
        remoteTypingExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            guard let self else { return }
            self.remoteTyping.prune()
            self.remoteTypingVersion &+= 1
            self.scheduleRemoteTypingExpiry()
        }
    }

    func loadCallDropDiagnostics() async -> [String: Int] {
        guard phase == .connected, let owner = link, receptionGeneration != 0 else { return [:] }
        let generation = receptionGeneration
        guard let reply = try? await owner.callForwarded([
            "action": "call_diagnostics",
            "generation": generation
        ]), reply.kind == "call_diagnostics" else { return [:] }
        return reply.callDropped ?? [:]
    }

    func issue(_ code: String?) -> String {
        switch code {
        case "approval_required": AppLanguage.text("需要重新授权")
        case "saved_device_approval_required": AppLanguage.text("当前会话已失效，可以请求另一台设备确认登录")
        case "saved_device_trust_rejected":
            AppLanguage.text("没有可用的本机设备授权，请重新扫码")
        case "account_mismatch": AppLanguage.text("账号与授权范围不符")
        case "transport_unavailable": AppLanguage.text("无法连接授权服务")
        case "unsupported_confirmation": AppLanguage.text("微信需要局域网确认；启用后请重新扫码")
        case "not_approved": AppLanguage.text("微信尚未确认本次授权，请重新扫码并在微信中确认")
        case "login_service_error": AppLanguage.text("微信返回了授权错误，未打开收件箱。")
        case "login_route_unapproved": AppLanguage.text("授权接入地址尚未获准，未发送登录请求到该地址。")
        case "login_region_unapproved": AppLanguage.text("微信要求换到另一个地区的接入地址，本机没有批准该地址。")
        case "login_challenge_invalid": AppLanguage.text("本次扫码授权已失效，未打开收件箱。")
        case "login_exchange_unverified": AppLanguage.text("未能核验最后的登录响应，未打开收件箱。")
        case "rejected": AppLanguage.text("微信未完成本次授权，请重新扫码")
        case "lan_configuration": AppLanguage.text("Wi-Fi 地址变更或不可用，请重新核对扫码设备地址")
        case "lan_confirmation_failed": AppLanguage.text("局域网确认未完成，请核对 Wi-Fi 和扫码设备地址后重新扫码")
        case "login_poll_failed": AppLanguage.text("无法核对登录状态，本次登录已停止。请重新发起登录。")
        case "invalid_configuration": AppLanguage.text("登录选项无效，请检查后重试。")
        case "needs_login": AppLanguage.text("没有可用的设备授权。请改用扫码登录，或允许自动回退到扫码。")
        case "expired": AppLanguage.text("授权已过期")
        case "qr_refresh_failed": AppLanguage.text("未能换码，请重新发起扫码授权")
        case "vault_missing": AppLanguage.text("本机没有可恢复的授权，请扫码")
        case "vault_invalid": isPhoneDirectSetup ? AppLanguage.text("本机授权已失效，请重新扫码") :
            AppLanguage.text("本机授权记录无效，请删除记录后重新扫码")
        case "vault_unavailable": AppLanguage.text("无法访问本机钥匙串。请解锁设备并确认已设置锁屏密码")
        default: AppLanguage.text("授权连接未完成")
        }
    }
}
