import Foundation
import Network
import Observation
#if os(iOS)
import AVFoundation
import AVKit
import UIKit
#endif

struct NativeReply: Decodable {
    let verifiedFile: AttachmentReceipt?
    let verifiedVideo: VideoFileReceipt?
    let verifiedPicture: OriginalPictureReceipt?
    let kind: String
    let error: String?
    let syncTransport: String?
    let summaryText: String?
    let account: String?
    let pairedAccountHint: String?
    let pairingDiagnosticCode: String?
    let ownNickname: String?
    let qr: [UInt8]?
    let qrScanSeconds: Int?
    let qrApprovalSeconds: Int?
    let qrRefreshesRemaining: Int?
    let pairingSeconds: Int?
    let lanState: String?
    let page: SyncPage?
    let serverID: String?
    let directory: DirectoryPage?
    let directoryNames: [ContactProfile]?
    let contact: ContactProfile?
    let conversationContacts: [ContactProfile]?
    let roster: GroupRoster?
    let avatar: ContactAvatarReply?
    let channelsCover: ChannelsCoverReply?
    let imagePreview: Data?
    let previewLimited: Bool?
    let pictureMotion: PictureMotionPayload?
    let library: StickerLibraryResult?
    let forwarded: ForwardedText?
    let discovery: FriendDiscovery?
    let remark: ContactRemarkSnapshot?
    let remarkOutcome: ContactRemarkResult?
    let contactPrivacy: ContactPrivacySnapshot?
    let privacyOutcome: ContactPrivacyResult?
    let contactRemoval: ContactRemovalSnapshot?
    let removalOutcome: ContactRemovalResult?
    let groupCreation: GroupCreationResult?
    let groupManagement: GroupManagementRead?
    let groupAnnouncement: GroupAnnouncement?
    let groupEdit: GroupEditResult?
    let threadPreferences: ThreadPreferences?
    let threadPreferenceOutcome: ThreadPreferenceResult?
    let readOutcome: ConversationReadResult?
    let push: ForegroundPushSnapshot?
    let contactChanges: ContactChangePage?
    let contactObservation: ContactChangeObservation?
    let logout: AccountLogoutReceipt?
    let callDecline: CallDeclineReceipt?
    let voiceCall: VoiceCallReceipt?

    private enum CodingKeys: String, CodingKey {
        case verifiedFile, verifiedVideo, verifiedPicture, kind, error, summaryText, account, pairedAccountHint, pairingDiagnosticCode, ownNickname, qr, page, serverID, directory, directoryNames, contact, roster, avatar, channelsCover, conversationContacts,
             imagePreview, previewLimited, pictureMotion, library, forwarded, discovery, remark, remarkOutcome, contactPrivacy,
             qrScanSeconds, qrApprovalSeconds, qrRefreshesRemaining, pairingSeconds, lanState,
             privacyOutcome, contactRemoval, removalOutcome, groupCreation, groupManagement, groupAnnouncement,
             groupEdit, threadPreferences, threadPreferenceOutcome, readOutcome, push, logout, callDecline, voiceCall
        case contactChanges = "contact_changes"
        case contactObservation = "contact_observation"
        case syncTransport
    }
}

enum LogoutOutcome: String, Codable {
    case submitting, confirmed, rejected, unknown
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
        case .confirmed: credentialsCleared && serviceCode == 0
        case .rejected: credentialsCleared && serviceCode.map { $0 != 0 } == true
        case .unknown: credentialsCleared && serviceCode == nil
        case .notSubmitted: serviceCode == nil
        case .submitting: false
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
            case .submitting, .unknown: String(localized: "已断开本机，服务器退出结果未确认。")
            case .confirmed: String(localized: "微信已确认退出。")
            case .rejected: String(localized: "微信未接受退出请求。本机已断开。")
            case .notSubmitted: String(localized: "未向微信提交退出。本机已断开。")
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
              saved.record.map({ $0.account == account &&
                  ($0.outcome != .confirmed || $0.credentialsCleared) }) ?? true else {
            throw InboxError.invalidSnapshot
        }
        return saved.record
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

    private func save(_ record: Record?) throws {
        try disk.save(JSONEncoder().encode(Stored(account: account, record: record)))
    }
}

struct ForegroundPushSnapshot: Decodable {
    enum State: String, Decodable {
        case starting, listening, reconnecting, polling

        var title: String {
            switch self {
            case .starting: String(localized: "正在启动前台接收")
            case .listening: String(localized: "前台自动接收")
            case .reconnecting: String(localized: "正在重连，期间会定时补拉")
            case .polling: String(localized: "前台定时补拉消息")
            }
        }
    }

    let state: State
    let messagesPending: Bool
    var contactsPending: Bool? = nil

    private enum CodingKeys: String, CodingKey {
        case state
        case messagesPending = "messages_pending"
        case contactsPending = "contacts_pending"
    }
}

// Hints survive a busy composer, an uncommitted read, and a lost long link.
// Only a committed page drain clears work; retries here are read-only.
struct ForegroundInboxPlan {
    private(set) var pending = false
    private(set) var quietCatchUp: Bool
    private var firstObservation: ContinuousClock.Instant?
    private var lastCommitted: ContinuousClock.Instant?
    private var previousPushState: ForegroundPushSnapshot.State?
    private var retryAt: ContinuousClock.Instant?
    private var failureDelay = 12
    var nextStart: ContinuousClock.Instant?
    var started = false
    var liveSince: Date?
    var contacts = ForegroundContactPlan()
    var directoryNames = DirectoryNameSchedule()
    var groupRosters = ForegroundRosterSchedule()
    var groupDetails = ForegroundRosterSchedule()
    var directoryNameRound: UUID?
    var nicknameAttempts = 0

    init(catchUpOnReturn: Bool = false) {
        pending = catchUpOnReturn
        quietCatchUp = catchUpOnReturn
    }

    mutating func observe(_ snapshot: ForegroundPushSnapshot, backlog: Bool = false, at now: ContinuousClock.Instant) {
        if snapshot.contactsPending == true { contacts.hinted = true }
        pending = pending || snapshot.messagesPending || backlog
        if firstObservation == nil { firstObservation = now }
        let reference = lastCommitted ?? firstObservation ?? now
        let interval: Duration = snapshot.state == .listening ? .seconds(20) : .seconds(10)
        // A listening socket does not establish that every hint was received.
        // Use the same committed cursor even when no hint arrives.
        if now >= reference + interval || (snapshot.state == .polling && previousPushState != .polling) {
            pending = true
        }
        previousPushState = snapshot.state
    }

    func shouldRefresh(at now: ContinuousClock.Instant, busy: Bool) -> Bool {
        pending && !busy && (retryAt.map { now >= $0 } ?? true)
    }

    mutating func completed(_ committed: Bool, backlog: Bool = false, at now: ContinuousClock.Instant) {
        pending = !committed || backlog
        if committed { lastCommitted = now }
        if !pending { quietCatchUp = false }
        retryAt = now.advanced(by: .seconds(committed ? 2 : failureDelay))
        failureDelay = committed ? 12 : min(failureDelay * 2, 60)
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
            state.pending.count <= 8_000 && (nextPage.map { now >= $0 } ?? true)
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

private enum NativeIssue: Error {
    case invalidProfile, invalidReply, unavailable, sourceCannotOpen
}

/// One worker per native owner. Capturing self in work submitted to the queue
/// keeps the pointer alive until the operation returns.
private final class FileTransferSignal: @unchecked Sendable {
    let pointer: OpaquePointer

    init() throws {
        guard let value = xm_file_transfer_new() else { throw NativeIssue.unavailable }
        pointer = value
    }

    func cancel() { xm_file_transfer_cancel(pointer) }
    var progress: UInt64 { xm_file_transfer_progress(pointer) }
    deinit { xm_file_transfer_free(pointer) }
}

private final class NativeLink: @unchecked Sendable {
    enum Submission {
        case picture(OutgoingPicture)
        case file(OutgoingFile)
        case video(OutgoingVideo)
        case voice(OutgoingVoice)
        case sticker(OutgoingSticker)
        case savePreparedSticker(OutgoingSticker)
    }

    private let handle: OpaquePointer
    private let queue = DispatchQueue(label: "dev.agentwechat.xiaomei.native-session", qos: .userInitiated)
    private let modelQueue = DispatchQueue(label: "dev.agentwechat.xiaomei.summary-model", qos: .userInitiated)

    init(profile: Data, installation: UUID? = nil, directVault: Data? = nil) throws {
        let raw = profile.withUnsafeBytes { profileBytes in
            let bytes = profileBytes.bindMemory(to: UInt8.self)
            guard var id = installation?.uuid else {
                return directVault == nil ? xm_session_new(bytes.baseAddress, bytes.count) : nil
            }
            return withUnsafeBytes(of: &id) { value in
                let key = value.bindMemory(to: UInt8.self)
                if let directVault {
                    return directVault.withUnsafeBytes { rawVault in
                        let vault = rawVault.bindMemory(to: UInt8.self)
                        return xm_session_new_with_direct_route(bytes.baseAddress, bytes.count, vault.baseAddress,
                                                                vault.count, key.baseAddress, key.count)
                    }
                }
                return xm_session_new_with_installation(bytes.baseAddress, bytes.count, key.baseAddress, key.count)
            }
        }
        guard let raw else { throw NativeIssue.invalidProfile }
        self.handle = raw
    }

    deinit {
        xm_session_cancel(handle)
        let address = UInt(bitPattern: handle)
        queue.async {
            xm_session_free(OpaquePointer(bitPattern: address))
        }
    }

    #if os(iOS)
    func takeCallAudio(_ id: String, generation: UInt64) async -> CallAudioPort? {
        let bytes = Array(id.utf8)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let value = bytes.withUnsafeBufferPointer {
                    xm_session_take_call_audio(handle, generation, $0.baseAddress, $0.count)
                }
                continuation.resume(returning: value.map { CallAudioPort(owning: $0) })
            }
        }
    }
    func takeCallVideo(_ id: String, generation: UInt64) async -> CallVideoPort? {
        let bytes = Array(id.utf8)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let value = bytes.withUnsafeBufferPointer {
                    xm_session_take_call_video(handle, generation, $0.baseAddress, $0.count)
                }
                continuation.resume(returning: value.map { CallVideoPort(owning: $0) })
            }
        }
    }
    func takeConferenceVideo(_ id: String, generation: UInt64) async -> ConferenceVideoPort? {
        let bytes = Array(id.utf8)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let value = bytes.withUnsafeBufferPointer {
                    xm_session_take_conference_video(handle, generation, $0.baseAddress, $0.count)
                }
                continuation.resume(returning: value.map { ConferenceVideoPort(owning: $0) })
            }
        }
    }
    #endif

    func call(_ object: [String: Any], binary: Submission? = nil, forModel: Bool = false) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        return try await withCheckedThrowingContinuation { continuation in
            (forModel ? modelQueue : queue).async { [self] in
                do {
                    let data = request.withUnsafeBytes {
                        let control = $0.bindMemory(to: UInt8.self)
                        switch binary {
                        case .picture(let picture):
                            return picture.jpeg.withUnsafeBytes {
                                let jpeg = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_picture(handle, control.baseAddress, control.count,
                                                               jpeg.baseAddress, jpeg.count)
                            }
                        case .file(let attachment):
                            return attachment.bytes.withUnsafeBytes {
                                let bytes = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_file(handle, control.baseAddress, control.count,
                                                            bytes.baseAddress, bytes.count)
                            }
                        case .video(let video):
                            return video.movie.withUnsafeBytes {
                                let movie = $0.bindMemory(to: UInt8.self)
                                return video.poster.withUnsafeBytes {
                                    let poster = $0.bindMemory(to: UInt8.self)
                                    return xm_session_send_video(handle, control.baseAddress, control.count,
                                        movie.baseAddress, movie.count, poster.baseAddress, poster.count)
                                }
                            }
                        case .voice(let voice):
                            return voice.pcm.withUnsafeBytes {
                                let audio = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_voice(handle, control.baseAddress, control.count,
                                                             audio.baseAddress, audio.count)
                            }
                        case .sticker(let sticker):
                            return sticker.original.withUnsafeBytes {
                                let gif = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_sticker(handle, control.baseAddress, control.count,
                                                               gif.baseAddress, gif.count)
                            }
                        case .savePreparedSticker(let sticker):
                            return sticker.original.withUnsafeBytes {
                                let gif = $0.bindMemory(to: UInt8.self)
                                return xm_session_save_prepared_sticker(handle, control.baseAddress, control.count,
                                                                       gif.baseAddress, gif.count)
                            }
                        case nil:
                            return xm_session_call(handle, control.baseAddress, control.count)
                        }
                    }
                    defer { xm_session_reply_free(data) }
                    guard let bytes = data.bytes, data.len > 0, data.len <= 2 * 1024 * 1024 else {
                        throw NativeIssue.invalidReply
                    }
                    let reply = try JSONDecoder().decode(NativeReply.self, from: Data(bytes: bytes, count: data.len))
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    enum FetchKind: Sendable {
        case channels, voice, encodedVoice, sticker, librarySticker, packArchive
        var limit: Int {
            switch self {
            case .channels: PrivateClip.channelsMaxBytes
            case .voice: VoiceWave.maxBytes
            case .encodedVoice: VoiceWave.maxEncodedBytes
            case .sticker, .librarySticker: StickerFrames.receiveLimit
            case .packArchive: StickerPackBundle.maxBytes
            }
        }
    }

    func sendDiskFile(_ object: [String: Any], staging: AttachmentStaging,
                      signal: FileTransferSignal, video: OutgoingVideo? = nil,
                      picture: OutgoingPicture? = nil) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self, signal, staging] in
                    let handles: AttachmentSendHandles
                    do { handles = try staging.openSendHandles() }
                    catch {
                        continuation.resume(throwing: NativeIssue.sourceCannotOpen)
                        return
                    }
                    let reply = request.withUnsafeBytes {
                        let raw = $0.bindMemory(to: UInt8.self)
                        if let video {
                            return video.movie.withUnsafeBytes { clip in
                                video.poster.withUnsafeBytes { poster in
                                    xm_session_send_original_video(handle, raw.baseAddress, raw.count,
                                        clip.bindMemory(to: UInt8.self).baseAddress, clip.count,
                                        poster.bindMemory(to: UInt8.self).baseAddress, poster.count,
                                        handles.source, handles.journal, signal.pointer)
                                }
                            }
                        }
                        if let picture {
                            return picture.jpeg.withUnsafeBytes { display in
                                xm_session_send_original_picture(handle, raw.baseAddress, raw.count,
                                    display.bindMemory(to: UInt8.self).baseAddress, display.count,
                                    handles.source, handles.journal, signal.pointer)
                            }
                        }
                        return xm_session_send_file_from_fd(handle, raw.baseAddress, raw.count,
                                                            handles.source, handles.journal, signal.pointer)
                    }
                    defer { xm_session_reply_free(reply) }
                    guard let bytes = reply.bytes, (1...4096).contains(reply.len) else {
                        continuation.resume(throwing: NativeIssue.invalidReply)
                        return
                    }
                    do {
                        continuation.resume(returning: try JSONDecoder().decode(NativeReply.self,
                                                                                 from: Data(bytes: bytes, count: reply.len)))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { signal.cancel() }
    }

    enum StreamKind: Sendable { case file, video, originalPicture }

    func streamFile(_ object: [String: Any], into staging: AttachmentStaging,
                    kind: StreamKind = .file) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        let cancel = try FileTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self, cancel, staging] in
                    let reply = request.withUnsafeBytes {
                        let raw = $0.bindMemory(to: UInt8.self)
                        switch kind {
                        case .video:
                            return xm_session_fetch_video_into(handle, raw.baseAddress, raw.count, staging.descriptor, cancel.pointer)
                        case .originalPicture:
                            return xm_session_fetch_original_picture_into(handle, raw.baseAddress, raw.count, staging.descriptor, cancel.pointer)
                        case .file:
                            return xm_session_fetch_file_into(handle, raw.baseAddress, raw.count, staging.descriptor, cancel.pointer)
                        }
                    }
                    defer { xm_session_reply_free(reply) }
                    guard let bytes = reply.bytes, (1...4096).contains(reply.len) else {
                        continuation.resume(throwing: NativeIssue.invalidReply)
                        return
                    }
                    do {
                        continuation.resume(returning: try JSONDecoder().decode(NativeReply.self,
                                                                                 from: Data(bytes: bytes, count: reply.len)))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            cancel.cancel()
        }
    }

    func fetchMedia(_ object: [String: Any], size: UInt64? = nil, kind: FetchKind,
                    transfer: FileTransferSignal? = nil) async throws -> Data {
        let request = try JSONSerialization.data(withJSONObject: object)
        let signal: FileTransferSignal?
        switch kind {
        case .channels: signal = try (transfer ?? FileTransferSignal())
        case .voice, .encodedVoice, .sticker: signal = try FileTransferSignal()
        default: signal = nil
        }
        return try await withTaskCancellationHandler {
            if signal != nil { try Task.checkCancellation() }
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self, signal] in
                    let reply = request.withUnsafeBytes {
                        let raw = $0.bindMemory(to: UInt8.self)
                        switch kind {
                        case .channels: return xm_session_fetch_channels(handle, raw.baseAddress, raw.count, signal?.pointer)
                        case .voice, .encodedVoice: return xm_session_fetch_voice(handle, raw.baseAddress, raw.count, signal?.pointer)
                        case .sticker: return xm_session_fetch_sticker(handle, raw.baseAddress, raw.count, signal?.pointer)
                        case .librarySticker: return xm_session_library_sticker(handle, raw.baseAddress, raw.count)
                        case .packArchive: return xm_session_download_sticker_pack(handle, raw.baseAddress, raw.count)
                        }
                    }
                    defer { xm_session_reply_free(reply) }
                    guard let bytes = reply.bytes, reply.len > 0,
                          reply.len <= kind.limit,
                          size.map({ UInt64(reply.len) == $0 }) ?? true else {
                        continuation.resume(throwing: NativeIssue.invalidReply)
                        return
                    }
                    continuation.resume(returning: Data(bytes: bytes, count: reply.len))
                }
            }
        } onCancel: {
            signal?.cancel()
        }
    }

    func picturePreview(_ object: [String: Any]) async throws -> NativeReply {
        let control = try JSONSerialization.data(withJSONObject: object)
        let signal = try FileTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self, signal] in
                    let reply = control.withUnsafeBytes { buffer in
                        let raw = buffer.bindMemory(to: UInt8.self)
                        return xm_session_fetch_picture_preview(handle, raw.baseAddress, raw.count, signal.pointer)
                    }
                    defer { xm_session_reply_free(reply) }
                    guard let bytes = reply.bytes, (1...2 * 1024 * 1024).contains(reply.len) else {
                        continuation.resume(throwing: NativeIssue.invalidReply)
                        return
                    }
                    do {
                        continuation.resume(returning: try JSONDecoder().decode(NativeReply.self,
                            from: Data(bytes: bytes, count: reply.len)))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { signal.cancel() }
    }

    func revoke() { xm_session_cancel(handle) }
    func setPushForeground(_ foreground: Bool) -> UInt64 {
        xm_session_push_foreground(handle, foreground ? 1 : 0)
    }

    func setSceneParked(_ parked: Bool) -> Bool {
        xm_session_set_scene_parked(handle, parked ? 1 : 0) == 1
    }

    func waitForSceneQueue() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func suspendForCallPictureInPicture(_ id: String, generation: UInt64) -> Bool {
        let bytes = Array(id.utf8)
        return bytes.withUnsafeBufferPointer {
            xm_session_suspend_for_call_pip(handle, generation, $0.baseAddress, $0.count) == 1
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                xm_session_drain_push(handle)
                continuation.resume()
            }
        }
    }
}

enum NativeConnectionPhase: Equatable {
    case idle, requesting, waiting, scanned, approved, finishing, resuming, connected, loggingOut, closing, failed(String)

    var title: String {
        switch self {
        case .idle: String(localized: "未连接")
        case .requesting: String(localized: "正在请求登录")
        case .waiting: String(localized: "等待扫码")
        case .scanned: String(localized: "已扫码，等待授权")
        case .approved: String(localized: "已获授权")
        case .finishing: String(localized: "正在确认账户")
        case .resuming: String(localized: "正在恢复授权连接")
        case .connected: String(localized: "已连接")
        case .loggingOut: String(localized: "正在退出微信")
        case .closing: String(localized: "正在断开")
        case .failed(let reason): reason
        }
    }
}

enum NativePairingOpenResult {
    case opened, inboxUnavailable, interrupted
    case rejected(message: String, accountHint: String?, diagnostic: String?)
}

/// Restoring a saved login stays bound to the same configured account,
/// installation, and authorized transport.
@MainActor
@Observable
final class NativeWorkspace: TextSubmissionDriver, PictureSubmissionDriver, FileSubmissionDriver, VideoSubmissionDriver, VoiceSubmissionDriver, StickerSubmissionDriver, RecallDriver, LinkSubmissionDriver, FriendAcceptanceDriver, ContactRemarkDriver, ContactPrivacyDriver, ContactRemovalDriver, GroupCreationDriver, GroupEditDriver, ThreadPreferenceDriver, ConversationReadDriver, DiskFileSubmissionDriver {
    let account: String
    private let profile: Data
    private var ownNickname: String?
    var accountDisplayName: String { phase == .connected ? ownNickname ?? account : account }
    private let installation: UUID?
    private let phoneVault: Data?
    var isPhoneDirectSetup: Bool { phoneVault != nil }
    let directRouteCoverage: DirectPhoneRouteCoverage?
    @ObservationIgnored private let logoutDisk: (any InboxPersistence)?
    @ObservationIgnored private var link: NativeLink?
    @ObservationIgnored private var lease = UUID()
    @ObservationIgnored private var accountStore: DemoStore?
    @ObservationIgnored private var libraryJournal: StickerLibraryJournal?
    @ObservationIgnored private var libraryMutationRunning = false
    @ObservationIgnored private var activeScopedSends = 0
    @ObservationIgnored private var readingForward = false
    @ObservationIgnored private var friendJournal: FriendRequestJournal?
    @ObservationIgnored private var friendDiscovery: (match: FriendDiscovery, until: ContinuousClock.Instant)?
    @ObservationIgnored private var friendDiscoveryEpoch = UUID()
    @ObservationIgnored private var discoveringFriend = false
    @ObservationIgnored private var submittingFriend = false
    @ObservationIgnored private var remarkSnapshot: ContactRemarkSnapshot?
    @ObservationIgnored private var workingContactEdit = false
    @ObservationIgnored private var remarkEpoch = UUID()
    @ObservationIgnored private var privacySnapshot: ContactPrivacySnapshot?
    @ObservationIgnored private var privacyEpoch = UUID()
    @ObservationIgnored private var removalSnapshot: ContactRemovalSnapshot?
    @ObservationIgnored private var removalEpoch = UUID()
    @ObservationIgnored private var groupManagementSnapshot: GroupManagementSnapshot?
    @ObservationIgnored private var groupManagementEpoch = UUID()
    @ObservationIgnored private var threadPreferenceSnapshot: ThreadPreferences?
    @ObservationIgnored private var threadPreferenceEpoch = UUID()
    @ObservationIgnored private var diskFileSignal: FileTransferSignal?
    private var appInForeground = false
    #if os(iOS)
    @ObservationIgnored private var foregroundReturnRestore = ForegroundReturnRestore()
    @ObservationIgnored private var foregroundRestoreTask: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var parkedSessionLease: UUID?
    #endif
    @ObservationIgnored private var receptionGeneration: UInt64 = 0
    @ObservationIgnored private var receptionTask: Task<Void, Never>?
    @ObservationIgnored private var lastKeywordWebhookProbe: ContinuousClock.Instant?
    @ObservationIgnored private var lastSummaryModelProbe: ContinuousClock.Instant?
    @ObservationIgnored private var summaryModelBusy = false
    @ObservationIgnored private var callNoticeExpiry: Task<Void, Never>?
    private var callNotices = ForegroundCallNotices()
    private(set) var decliningCall: String?
    private(set) var callActionNotice: String?
    #if os(iOS)
    private let voiceAudio = CallDeviceAudio()
    private(set) var avatarEpoch = UUID()
    @ObservationIgnored private var avatarCache = ContactAvatarCache<UIImage>()
    @ObservationIgnored private lazy var avatarDiskCache: ContactAvatarDiskCache? = {
        guard let root = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return nil }
        return .init(directory: ContactAvatarDiskCache.accountDirectory(account, beneath:
            root.appendingPathComponent("XiaoeMei-Avatars", isDirectory: true)))
    }()
    @ObservationIgnored private var avatarInFlight = false
    @ObservationIgnored private var channelsCoverCache = ForegroundImageCache<MessageKey, UIImage>(limit: 24)
    @ObservationIgnored private var channelsCoverBudget = 24
    @ObservationIgnored private var voiceTask: Task<Void, Never>?
    @ObservationIgnored private var videoTask: Task<Void, Never>?
    private(set) var voiceDisplay: VoiceCallDisplay?
    private(set) var callVideoReceiver: CallVideoReceiver?
    private(set) var callHasPicture = false
    private(set) var callVideoRotated = false
    private(set) var conferenceVideoChoices: [ConferenceVideoChoice] = []
    private(set) var conferenceVideoFocus: UInt32?
    private(set) var conferenceVideoUnavailable = false
    private(set) var callMicAllowed = false
    private(set) var callCameraAllowed = false
    private(set) var callCameraStatus: CallCameraStatus = .unavailable
    private(set) var callCameraPreview: AVCaptureSession?
    @ObservationIgnored private var cameraPort: CallVideoPort?
    @ObservationIgnored private var callCamera: CallCameraCapture?
    @ObservationIgnored private var cameraWanted = false
    @ObservationIgnored private var cameraGeneration: UInt32 = 0
    @ObservationIgnored private var cameraSupportsPictureInPicture = false
    @ObservationIgnored private var systemPictureInPicture: CallPictureInPicture?
    @ObservationIgnored private var pictureInPictureReturn: Task<Void, Never>?
    @ObservationIgnored private var resumeInlineVideo = false
    private(set) var pictureInPictureCallID: String?
    private(set) var backgroundPictureInPictureCallID: String?
    #endif
    @ObservationIgnored private var mediaMonitor: NWPathMonitor?
    @ObservationIgnored private var mediaMonitorToken = UUID()
    @ObservationIgnored private var automaticMediaTask: Task<Void, Never>?
    @ObservationIgnored private var automaticMediaToken = UUID()
    @ObservationIgnored private var automaticMediaQueue: [AutomaticMediaItem] = []
    @ObservationIgnored private var nextAutomaticMediaAfter: ContinuousClock.Instant?
    private var automaticMediaCache = AutomaticMediaCache()
    @ObservationIgnored private var mediaSessionBudget = 64 * MediaDownloadPolicy.mib
    private(set) var mediaNetwork = MediaDownloadNetwork()
    private(set) var automaticMediaActivity = AutomaticMediaActivity()
    private(set) var automaticMediaWaiting = 0
    private(set) var automaticMediaCachedBytes: UInt64 = 0
    private(set) var diskFileProgress: DiskFileProgress?
    private var completedUploadOffers: [(operation: String, deadline: ContinuousClock.Instant)] = []
    private var manualDownloadJournal = LocalDownloadJournal()
    struct ForegroundChatNotice: Identifiable {
        let id = UUID()
        let message: MessageKey
        let expires: ContinuousClock.Instant
    }
    private(set) var foregroundChatNotice: ForegroundChatNotice?
    @ObservationIgnored private var foregroundChatNoticeExpiry: Task<Void, Never>?
    #if os(iOS)
    @ObservationIgnored private var foregroundChatSoundPacer = ForegroundChatSoundPacer()
    @ObservationIgnored private var foregroundCallSoundPacer = ForegroundCallSoundPacer()
    #endif
    private(set) var phase: NativeConnectionPhase = .idle
    private(set) var qr: Data?
    private(set) var pairingWindow: NativePairingWindow?
    @ObservationIgnored private var pairingStartedOnPhone = false
    private var pairingLAN: NativePairingLAN?
    private(set) var pairingLANStatus: String?
    private(set) var inbox: DemoStore?
    private(set) var checking = false
    private(set) var syncing = false
    private(set) var savedOnDevice = false
    private(set) var vaultBusy = false
    private(set) var vaultMessage: String?
    private(set) var receptionState: ForegroundPushSnapshot.State?
    private var lastSyncTransport: String?
    var receiveDiagnostic: String? {
        guard let code = inbox?.lastReceiveCode else { return nil }
        return lastSyncTransport.map { "\(code.rawValue) / \($0)" } ?? code.rawValue
    }
    private(set) var updatingContactChanges = false
    private(set) var updatingDirectoryNames = false
    @ObservationIgnored private var directoryNameRound = UUID()
    @ObservationIgnored private var displayedNamePeers: [String] = []
    @ObservationIgnored private var directoryInventory = ForegroundDirectorySchedule()
    @ObservationIgnored private var updatingConversationMetadata = false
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
        let keywordWebhookUrls: [String]?
        let keywordWebhookApproval: String?
        let summaryModelUrls: [String]?
    }
    let voiceAnswerConfigured: Bool
    private let avatarConfigured: Bool
    private let channelsCoverConfigured: Bool
    let keywordWebhookURLs: [String]
    let keywordWebhookApproval: String?
    let summaryModelURLs: [String]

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
          phoneVault: Data? = nil) {
        guard !profile.isEmpty, profile.count <= 16_384,
              let binding = try? JSONDecoder().decode(ProfileAccount.self, from: profile),
              !binding.account.isEmpty, binding.account.utf8.count <= 256 else { return nil }
        self.profile = profile
        self.installation = installation
        self.phoneVault = phoneVault
        let routeCoverage = phoneVault == nil ? nil : DirectPhoneRouteCoverage(profile)
        self.directRouteCoverage = routeCoverage
        self.logoutDisk = logoutDisk
        self.account = binding.account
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
        self.keywordWebhookURLs = Array((binding.keywordWebhookUrls ?? []).prefix(4)).filter(KeywordWebhookTarget.valid)
        self.keywordWebhookApproval = phoneVault == nil ? nil : binding.keywordWebhookApproval
        self.summaryModelURLs = Array((binding.summaryModelUrls ?? []).prefix(4)).filter(SummaryModelConfiguration.validEndpoint)
    }

    private func newNativeLink() throws -> NativeLink {
        try NativeLink(profile: profile, installation: installation, directVault: phoneVault)
    }

    private func permitsPairingWiFi(_ scope: NativePairingLAN?) -> Bool {
        guard let scope else { return true }
        #if os(iOS)
        return scope.isOnCurrentWiFi
        #else
        return false
        #endif
    }

    func begin(lan: NativePairingLAN? = nil, qrRenewals: Int = 0, startedOnPhone: Bool = false) async {
        guard appInForeground, canAccessPairingData, !vaultBusy, !Task.isCancelled,
              (0...NativePairingWindow.maxRenewals).contains(qrRenewals) else { return }
        switch phase {
        case .idle, .failed: break
        default: return
        }
        guard permitsPairingWiFi(lan) else {
            retire(as: .failed(issue("lan_configuration"))); return
        }
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        pairingLAN = lan
        pairingLANStatus = nil
        pairingStartedOnPhone = startedOnPhone
        phase = .requesting
        let request = lease
        do {
            let owner = try newNativeLink()
            link = owner
            var input: [String: Any] = ["action": "begin", "qr_refreshes": qrRenewals]
            if let lan { input["lan"] = ["local": lan.local, "scanner": lan.scanner] }
            let reply = try await owner.call(input)
            guard current(owner, request), appInForeground, !Task.isCancelled else { return }
            guard permitsPairingWiFi(lan) else {
                retire(as: .failed(issue("lan_configuration"))); return
            }
            guard reply.kind == "challenge", reply.qrRefreshesRemaining == qrRenewals,
                  let bytes = reply.qr, !bytes.isEmpty, bytes.count <= 192 * 1024,
                  let window = NativePairingWindow(scan: reply.qrScanSeconds, approval: reply.qrApprovalSeconds,
                                                   renewals: qrRenewals)
            else { retire(as: .failed(issue(reply.error))); return }
            qr = Data(bytes)
            pairingWindow = window
            phase = .waiting
        } catch {
            if lease == request && phase == .requesting { retire(as: .failed(String(localized: "无法启动授权连接"))) }
        }
    }

    func checkApproval() async {
        guard appInForeground, canAccessPairingData, !Task.isCancelled, (phase == .waiting || phase == .scanned),
              !checking, let owner = link, var window = pairingWindow else { return }
        guard permitsPairingWiFi(pairingLAN) else {
            retire(as: .failed(issue("lan_configuration"))); return
        }
        let now = ContinuousClock.now
        guard window.startPoll(at: now) else {
            if window.step(at: now, checking: false) == .expire { retire(as: .failed(issue("expired"))) }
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
                } else { retire(as: .failed(issue(reply.error))) }
                return
            }
            guard latest.observe(state, remaining: reply.pairingSeconds, at: .now) else {
                retire(as: .failed(issue("expired"))); return
            }
            pairingWindow = latest
            pairingLANStatus = reply.lanState
            switch state {
            case .waiting: phase = .waiting
            case .scanned: qr = nil; phase = .scanned
            case .approved: qr = nil; phase = .approved
            }
        } catch {
            if current(owner, request), canAccessPairingData, pairingWindow?.id == window.id {
                retire(as: .failed(String(localized: "无法核对授权结果")))
            }
        }
    }

    var activePairingPollID: UUID? { pairingWindow?.pollingID(whileActive: appInForeground) }

    func followPairing(_ id: UUID) async {
        while appInForeground, canAccessPairingData, !Task.isCancelled,
              let window = pairingWindow, window.id == id {
            switch window.step(at: .now, checking: checking) {
            case .expire: retire(as: .failed(issue("expired"))); return
            case .poll: await checkApproval()
            case .wait(let deadline):
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            }
        }
    }

    func cancelPairingIfActive() {
        switch phase {
        case .requesting, .waiting, .scanned, .approved, .finishing: retire(as: .idle)
        default: break
        }
    }

    func finish() async -> NativePairingOpenResult {
        guard appInForeground, canAccessPairingData, !Task.isCancelled, phase == .approved, !checking,
              let owner = link, let window = pairingWindow else { return .interrupted }
        func reject(_ message: String, accountHint: String? = nil, diagnostic: String? = nil) -> NativePairingOpenResult {
            retire(as: .failed(message))
            return .rejected(message: message, accountHint: accountHint, diagnostic: diagnostic)
        }
        guard permitsPairingWiFi(pairingLAN) else {
            return reject(issue("lan_configuration"))
        }
        guard window.secondsLeft() > 0 else { return reject(issue("expired")) }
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
                return reject(issue(error), accountHint: error == "account_mismatch" && isPhoneDirectSetup ? hint : nil,
                              diagnostic: diagnostic)
            }
            if isPhoneDirectSetup {
                let saved = await changeRememberedLogin(action: "remember", freshlyPaired: true)
                guard current(owner, request), appInForeground, canAccessPairingData, !Task.isCancelled
                else { return .interrupted }
                if !saved, vaultMessage == nil {
                    vaultMessage = String(localized: "未能保存本机授权")
                }
            }
            try openConnectedInbox()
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
            return reject(String(localized: "无法打开账户收件箱"))
        }
    }

    var canRestoreFromForeground: Bool {
        guard appInForeground, canAccessPairingData, savedOnDevice, !vaultBusy, installation != nil,
              logoutRecord == nil else { return false }
        switch phase {
        case .idle, .failed: return true
        default: return false
        }
    }

    func resume() async {
        guard canRestoreFromForeground, !Task.isCancelled else { return }
        do {
            if let record = try logoutJournal().load() {
                logoutRecord = record
                savedOnDevice = false
                return
            }
        } catch {
            vaultMessage = String(localized: "暂时无法核对退出记录，请稍后重试")
            return
        }
        phase = .resuming
        vaultMessage = nil
        let request = lease
        do {
            let owner = try newNativeLink()
            link = owner
            let reply = try await owner.call(["action": "resume"])
            guard current(owner, request) else { return }
            guard appInForeground, canAccessPairingData, !Task.isCancelled else { retire(as: .idle); return }
            guard reply.kind == "connected", reply.account == account else {
                if ["approval_required", "vault_missing", "vault_invalid"].contains(reply.error ?? "") {
                    savedOnDevice = false
                }
                let detail = reply.error == "rejected" ?
                    String(localized: "暂时无法恢复连接，已保留本机授权，请稍后重试") : issue(reply.error)
                retire(as: .failed(detail))
                return
            }
            try openConnectedInbox()
            startForegroundReception(catchUpOnReturn: true)
        } catch {
            if lease == request { retire(as: .failed(String(localized: "未能恢复授权连接"))) }
        }
    }

    private func openConnectedInbox() throws {
        if accountStore == nil {
            let disk = try DiskInbox.appSupport(for: account)
            accountStore = DemoStore(liveAccount: account, disk: disk)
        }
        inbox = accountStore
        phase = .connected
        mediaSessionBudget = 64 * MediaDownloadPolicy.mib
        setupMediaMonitor()
    }

    func readRememberedLogin() async {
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
        return await changeRememberedLogin(action: "forget")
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

    static func installPhoneSetup(_ direct: DirectPhoneProfile, replacingSelection current: NativeWorkspace?)
        throws -> NativeWorkspace {
        guard bundledProfile(in: .main) == nil, UIApplication.shared.isProtectedDataAvailable else {
            throw DirectPhoneProfile.Issue.storageChanged
        }
        let disk = try DirectPhoneRoutes.appStorage()
        let catalog = try DirectPhoneRoutes.load(from: disk)
        let expected: DirectPhoneRoute?
        if let current {
            guard current.canRemovePhoneSetup else { throw DirectPhoneProfile.Issue.storageChanged }
            expected = try current.currentPhoneRoute(in: catalog)
        } else { expected = nil }
        let route = DirectPhoneRoute(new: direct)
        let updated = try catalog.adding(route, expected: expected)
        let workspace = try phoneWorkspace(for: route, installation: installationID())
        try updated.save(to: disk, replacing: catalog)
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

    var canRemovePhoneSetup: Bool {
        guard isPhoneDirectSetup, appInForeground, link == nil, !vaultBusy,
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

    var isDirectDeepSeekEnabled: Bool {
        isPhoneDirectSetup && summaryModelURLs == [DirectPhoneProfile.deepSeekEndpoint]
    }

    func configureDirectDeepSeek(_ enabled: Bool) async throws -> NativeWorkspace? {
        try await updatePhoneRoute { try $0.settingDeepSeek(enabled: enabled) }
    }

    func configureDirectWebhook(_ url: String?) async throws -> NativeWorkspace? {
        try await updatePhoneRoute { try $0.settingWebhook(url) }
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
            let catalog = try DirectPhoneRoutes.load(from: disk)
            try catalog.removing(expected: original).save(to: disk, replacing: catalog)
            LocalAutomationGrant(defaults: .standard).set(false, for: account)
            if let draft = ShortcutDraftInbox.shared.draft, draft.account == account {
                ShortcutDraftInbox.shared.cancel(draft.id)
            }
            return true
        } catch { return false }
    }

    var localAutomationGranted: Bool {
        guard LocalAutomationGrant(defaults: .standard).allows(account) else { return false }
        return (try? logoutJournal().load() == nil) == true
    }

    // Returns the resulting permission; removal does not require a connection.
    func setLocalAutomationGrant(_ allowed: Bool) -> Bool {
        let grant = LocalAutomationGrant(defaults: .standard)
        if allowed {
            guard appInForeground, phase == .connected, let inbox, inbox.hasOpenLiveInbox,
                  (try? logoutJournal().load() == nil) == true else { return false }
        }
        grant.set(allowed, for: account)
        return grant.allows(account)
    }

    static func readLocalAutomationCount(_ metric: LocalAutomationMetric, unlocked: Bool,
                                         bundle: Bundle = .main) throws -> Int {
        guard let account = configuredProfileAccount(in: bundle) else {
            throw LocalAutomationError.notConfigured
        }
        return try LocalAutomation.read(metric, account: account, unlocked: unlocked,
                                        grant: .init(defaults: .standard), logoutFenced: {
            try localLogoutJournal(account: account).load() != nil
        }, load: {
            try DiskInbox.appSupport(for: account).load()
        })
    }

    func shortcutDraftScope(store: DemoStore) -> UUID? {
        guard appInForeground else { return nil }
        return connectedInboxLease(store: store)
    }

    // The system Speech permission sheet can briefly deactivate the scene
    // without ending the account connection. The caller cancels on background.
    func connectedInboxLease(store: DemoStore) -> UUID? {
        #if os(iOS)
        guard parkedSessionLease == nil else { return nil }
        #endif
        guard phase == .connected, link != nil, inbox === store, store.hasOpenLiveInbox else { return nil }
        return lease
    }

    func submitShortcutDraft(_ intent: TextSubmission, scope: UUID, store: DemoStore,
                             permitsSource: () -> Bool) async -> TextSubmissionOutcome {
        await submitText(intent, authorized: { self.shortcutDraftScope(store: store) == scope && permitsSource() })
    }

    func summaryDeliveryScope(store: DemoStore) -> UUID? {
        guard !syncing, activeScopedSends == 0, !workingContactEdit,
              voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil else { return nil }
        return shortcutDraftScope(store: store)
    }

    func submitForegroundReply(_ body: String, review: ForegroundReplyReview,
                               scope: UUID, in store: DemoStore) async -> DeliveryPhase? {
        let admitted = {
            UIApplication.shared.isProtectedDataAvailable && self.summaryDeliveryScope(store: store) == scope
        }
        let driver = ForegroundReplyDriver(account: account) { intent in
            await self.submitText(intent, authorized: { admitted() && store.ownsForegroundReply(intent, review: review) })
        }
        return await store.submitForegroundReply(body, review: review, using: driver, permitted: admitted)
    }

    func testKeywordRecipient(_ review: KeywordForwardTest, scope: UUID, in store: DemoStore) async -> DeliveryPhase? {
        let admitted = {
            UIApplication.shared.isProtectedDataAvailable && self.summaryDeliveryScope(store: store) == scope
        }
        let driver = KeywordForwardDriver(account: account) { intent in
            await self.submitText(intent, authorized: { admitted() && store.ownsKeywordTest(intent, review: review) })
        }
        return await store.submitKeywordTest(review, using: driver, permitted: admitted)
    }

    func submitSummaryDelivery(_ intent: TextSubmission, scope: UUID, store: DemoStore,
                               permits: () -> Bool) async -> TextSubmissionOutcome {
        await submitText(intent, authorized: {
            self.summaryDeliveryScope(store: store) == scope && intent.delivery.scheduledSummary != nil && permits()
        })
    }

    struct CloudSummaryScope: Equatable {
        let lease: UUID
        let foreground: UInt64
    }

    func cloudSummaryScope(store: DemoStore) -> CloudSummaryScope? {
        guard let owner = link, inbox === store, store.hasOpenLiveInbox,
              UIApplication.shared.isProtectedDataAvailable, receptionGeneration != 0,
              receiving(owner, lease, receptionGeneration) else { return nil }
        return .init(lease: lease, foreground: receptionGeneration)
    }

    func completeSummary(_ config: SummaryModelConfiguration, prompt: String?, store: DemoStore,
                         scope: CloudSummaryScope) async throws -> String? {
        guard config.valid, summaryModelURLs.contains(config.endpoint),
              let owner = link, cloudSummaryScope(store: store) == scope else { throw SummaryModelIssue.interrupted }
        guard !summaryModelBusy else { throw SummaryModelIssue.unavailable }
        if prompt == nil {
            let now = ContinuousClock().now
            guard lastSummaryModelProbe.map({ $0.duration(to: now) >= .seconds(5) }) ?? true
            else { throw SummaryModelIssue.rateLimited }
            lastSummaryModelProbe = now
        }
        summaryModelBusy = true
        defer { summaryModelBusy = false }
        var request: [String: Any] = ["action":"summary_model", "account":account, "generation":scope.foreground,
                                      "url":config.endpoint, "model":config.model, "key":config.key]
        if let prompt { request["prompt"] = prompt }
        let result = try await owner.call(request, forModel: true)
        guard cloudSummaryScope(store: store) == scope else { throw SummaryModelIssue.interrupted }
        if prompt == nil, result.kind == "model_probe" { return nil }
        if prompt != nil, result.kind == "model_summary", let text = result.summaryText { return text }
        throw SummaryModelIssue(code: result.error)
    }
    #endif

    var canLogout: Bool {
        appInForeground && phase == .connected && !syncing && activeScopedSends == 0 &&
            !vaultBusy && !updatingContactChanges
    }

    func logoutSelection() -> UUID? { canLogout ? lease : nil }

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
            vaultMessage = String(localized: "无法保存退出记录，未向微信发送请求")
            return
        }
        #if os(iOS)
        LocalAutomationGrant(defaults: .standard).set(false, for: account)
        let shortcutDrafts = ShortcutDraftInbox.shared
        if let draft = shortcutDrafts.draft, draft.account == account { shortcutDrafts.cancel(draft.id) }
        #endif
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        let request = lease
        logoutRecord = intent
        savedOnDevice = false
        vaultMessage = nil
        phase = .loggingOut
        stopMediaMonitor()
        resetAutomaticMedia()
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
                    #if os(iOS)
                    // Also revoke here if the app was interrupted between
                    // the durable logout fence and clearing the preference.
                    LocalAutomationGrant(defaults: .standard).set(false, for: account)
                    #endif
                    guard try journal.allowNewRecord(after: blocked) else { return false }
                    logoutRecord = nil
                }
                savedOnDevice = true
                return true
            case "not_saved":
                savedOnDevice = false
                if let blocked, action == "forget" {
                    let record = try journal.markCredentialsCleared(for: blocked)
                    logoutRecord = record ?? blocked
                    return record?.credentialsCleared == true
                }
                return true
            default:
                if action == "saved_status", reply.error == "vault_invalid" {
                    savedOnDevice = false
                }
                if action != "saved_status" || isPhoneDirectSetup { vaultMessage = issue(reply.error) }
                return false
            }
        } catch {
            if lease == request {
                vaultMessage = String(localized: "本机授权记录暂不可用")
            }
            return false
        }
    }

    var mcpLoginAvailable: Bool { appInForeground }

    func mcpLoginSnapshot() -> LocalMCPLogin.Snapshot {
        let stage: LocalMCPLogin.Stage
        switch phase {
        case .idle: stage = .idle
        case .requesting, .resuming: stage = .starting
        case .waiting: stage = .awaitingScan
        case .scanned: stage = .awaitingApproval
        case .approved: stage = .approved
        case .finishing: stage = .finishing
        case .connected: stage = .connected
        case .closing: stage = .disconnecting
        case .loggingOut: stage = .loggingOut
        case .failed: stage = .failed
        }
        let canStart = appInForeground && !vaultBusy && (stage == .idle || stage == .failed)
        let canEnd = canLogout && voiceDisplay == nil && incomingCallNotice == nil && incomingConference == nil
        return .init(lease: lease, stage: stage, saved: savedOnDevice,
                     canDisconnect: appInForeground && (stage.signingIn || canEnd),
                     canLogout: canEnd,
                     canForget: appInForeground && installation != nil && !vaultBusy &&
                        (canStart || stage == .connected) && (savedOnDevice || logoutRecord?.credentialsCleared == false),
                     canStart: canStart)
    }

    func mcpLoginQRCode() -> LocalMCPLogin.QR? {
        guard appInForeground, phase == .waiting, let window = pairingWindow,
              window.secondsLeft() > 0, let qr else { return nil }
        return .init(challenge: window.id, png: qr)
    }

    func applyMCPLogin(_ entry: LocalMCPLogin.Entry, permitted: () -> Bool) async -> LocalMCPLogin.Outcome {
        guard !Task.isCancelled, lease == entry.lease, mcpLoginSnapshot().allows(entry.action),
              permitted() else { return .notApplied }
        switch entry.action {
        case .start(let force):
            if !force, canRestoreFromForeground { await resume() }
            else { await begin() }
            let state = mcpLoginSnapshot().stage
            return state == .connected || state.signingIn ? .started : .notApplied
        case .disconnect:
            close()
            return .disconnected
        case .logout:
            let previous = logoutRecord?.operation
            await logout(confirmedAccount: account, selection: entry.lease)
            guard let record = logoutRecord, record.operation != previous else { return .notApplied }
            switch record.outcome {
            case .confirmed: return .logoutConfirmed
            case .rejected: return .logoutRejected
            case .notSubmitted: return .logoutNotSubmitted
            case .submitting, .unknown: return .uncertain
            }
        case .forget:
            return await forgetLogin() ? .credentialsCleared : .uncertain
        }
    }

    #if os(iOS)
    func enteredBackground() {
        // A displayed ordinary QR is not an authenticated session. Keep the
        // same in-memory attempt; the inactive scene cannot start a new poll.
        if canSuspendDisplayedPairing || parkedSessionLease != nil { return }
        if let id = backgroundPictureInPictureCallID, voiceDisplay?.id == id,
           UIApplication.shared.isProtectedDataAvailable, systemPictureInPicture?.hasSystemWindow == true {
            return
        }
        if isPhoneDirectSetup, phase == .connected, UIApplication.shared.isProtectedDataAvailable,
           logoutRecord == nil, !vaultBusy, activeScopedSends == 0, !workingContactEdit, diskFileSignal == nil,
           let owner = link, owner.setSceneParked(true) {
            // Keep the authenticated owner, never its old UI or push permits.
            lease = UUID()
            parkedSessionLease = lease
            syncing = false
            inbox?.clearAttachmentDrafts()
            inbox?.clearVoiceRetryAudio()
            return
        }
        retire(as: .idle)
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
            else { self.retire(as: .idle) }
            self.activateForeground(catchUpOnReturn: resumed)
        }
    }

    private var mayAutomaticallyRestore: Bool {
        guard isPhoneDirectSetup, appInForeground, canAccessPairingData, installation != nil,
              logoutRecord == nil else { return false }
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
            defer { if self.foregroundRestoreTask?.id == id { self.foregroundRestoreTask = nil } }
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
        startAutomaticForegroundRestoreIfReady()
    }

    private func cancelAutomaticForegroundRestore() {
        foregroundReturnRestore.clear()
        foregroundRestoreTask?.task.cancel()
        foregroundRestoreTask = nil
    }
    #endif

    private var canAccessPairingData: Bool {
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
        if visible {
            #if os(iOS)
            if backgroundPictureInPictureCallID != nil {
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
            #if os(iOS)
            foregroundReturnRestore.clear()
            let wasRestoring = foregroundRestoreTask != nil && phase == .resuming
            foregroundRestoreTask?.task.cancel()
            foregroundRestoreTask = nil
            if wasRestoring { retire(as: .idle); return }
            #endif
            stopMediaMonitor()
            resetAutomaticMedia()
            if !suspendingScene || !canSuspendDisplayedPairing {
                cancelPairingIfActive()
            }
            if phase == .loggingOut { retire(as: .idle) }
            else {
                #if os(iOS)
                if suspendForPictureInPicture() { return }
                #endif
                stopForegroundReception()
            }
        }
    }

    private func activateForeground(catchUpOnReturn: Bool = false) {
        setupMediaMonitor()
        startForegroundReception(catchUpOnReturn: catchUpOnReturn)
        #if os(iOS)
        foregroundReturnRestore.foreground()
        startAutomaticForegroundRestoreIfReady()
        #endif
    }

    private func startForegroundReception(catchUpOnReturn: Bool = false) {
        #if os(iOS)
        guard parkedSessionLease == nil else { return }
        #endif
        guard appInForeground, phase == .connected, receptionTask == nil, let owner = link else { return }
        let generation = owner.setPushForeground(true)
        guard generation != 0 else { return }
        let request = lease
        receptionGeneration = generation
        receptionState = .starting
        #if os(iOS)
        avatarEpoch = UUID()
        #endif
        receptionTask = Task { [weak self, owner] in
            var plan = ForegroundInboxPlan(catchUpOnReturn: catchUpOnReturn)
            while !Task.isCancelled {
                guard await self?.receiveTick(owner, request: request, generation: generation, plan: &plan) == true
                else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stopForegroundReception(preservingCall: Bool = false) {
        if !preservingCall { _ = link?.setPushForeground(false) }
        inbox?.clearNotificationReaders()
        dismissForegroundChatNotice()
        #if os(iOS)
        avatarCache = .init()
        channelsCoverCache = .init(limit: 24)
        channelsCoverBudget = 24
        avatarEpoch = UUID()
        if !preservingCall {
            pictureInPictureReturn?.cancel()
            pictureInPictureReturn = nil
            backgroundPictureInPictureCallID = nil
            voiceAudio.stop()
            stopCallVideo()
            voiceTask?.cancel()
            voiceTask = nil
            voiceDisplay = nil
        }
        #endif
        callNoticeExpiry?.cancel()
        callNoticeExpiry = nil
        callNotices = .init()
        decliningCall = nil
        callActionNotice = nil
        receptionTask?.cancel()
        receptionTask = nil
        if !preservingCall { receptionGeneration = 0 }
        receptionState = nil
        updatingContactChanges = false
        updatingDirectoryNames = false
        updatingConversationMetadata = false
    }

    private func receiving(_ owner: NativeLink, _ request: UUID, _ generation: UInt64) -> Bool {
        current(owner, request) && appInForeground && phase == .connected &&
            receptionGeneration == generation && !Task.isCancelled
    }

    #if os(iOS)
    func canStartSystemPictureInPicture(for id: String) -> Bool {
        appInForeground && UIApplication.shared.isProtectedDataAvailable &&
            phase == .connected && receptionGeneration != 0 && callHasPicture &&
            voiceDisplay?.id == id && voiceDisplay?.video == true && voiceDisplay?.phase == .ready &&
            voiceDisplay?.pendingInvite == nil && !syncing && activeScopedSends == 0 &&
            pictureInPictureCallID == nil && AVPictureInPictureController.isPictureInPictureSupported()
    }

    func startSystemPictureInPicture(for id: String, source: UIView?) {
        guard canStartSystemPictureInPicture(for: id),
              let source, let pip = CallPictureInPicture(callID: id, source: source) else { return }
        pictureInPictureCallID = id
        systemPictureInPicture = pip
        callActionNotice = nil
        let attempt = pip.attempt
        pip.begin { [weak self] reason in
            guard let self, self.systemPictureInPicture?.attempt == attempt else { return }
            self.systemPictureInPicture = nil
            self.pictureInPictureCallID = nil
            let background = self.backgroundPictureInPictureCallID == id
            if !background {
                if case .unavailable = reason, self.voiceDisplay?.id == id {
                    self.callActionNotice = String(localized: "未能打开系统画中画，通话仍在应用内继续。")
                }
                return
            }
            if case .stopped(restoring: true) = reason, UIApplication.shared.isProtectedDataAvailable {
                // AVKit can finish stopping just before SwiftUI reports an active scene.
                self.pictureInPictureReturn = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.backgroundPictureInPictureCallID == id, !self.appInForeground else { return }
                    self.retire(as: .idle)
                }
            } else {
                self.retire(as: .idle)
            }
        }
    }

    private func suspendForPictureInPicture() -> Bool {
        guard let pip = systemPictureInPicture, pip.hasSystemWindow, let call = voiceDisplay,
              call.id == pip.callID, call.video, call.phase == .ready,
              UIApplication.shared.isProtectedDataAvailable, let owner = link,
              owner.suspendForCallPictureInPicture(call.id, generation: receptionGeneration) else { return false }
        backgroundPictureInPictureCallID = call.id
        if cameraWanted && !cameraSupportsPictureInPicture { turnOffCamera(notice: nil) }
        stopForegroundReception(preservingCall: true)
        return true
    }

    func protectedDataWillLock() {
        cancelPairingIfActive()
        if isPhoneDirectSetup, phase == .connected {
            retire(as: .idle)
            return
        }
        if parkedSessionLease != nil || systemPictureInPicture != nil || backgroundPictureInPictureCallID != nil {
            retire(as: .idle)
        }
    }

    private func ownsCallMedia(_ owner: NativeLink, _ request: UUID, _ generation: UInt64, _ id: String) -> Bool {
        guard current(owner, request), phase == .connected, receptionGeneration == generation,
              voiceDisplay?.id == id, !Task.isCancelled else { return false }
        return appInForeground ||
            (backgroundPictureInPictureCallID == id && UIApplication.shared.isProtectedDataAvailable)
    }
    #endif

    func localReader(for thread: String, in store: DemoStore) -> LocalConversationReader? {
        guard let owner = link, inbox === store, store.canReadLocalThread(thread) else { return nil }
        let request = lease, generation = receptionGeneration
        guard generation != 0, receiving(owner, request, generation) else { return nil }
        return LocalConversationReader(store: store, thread: thread, observeMedia: { [weak self, weak store] row in
            guard let self, let store else { return .init() }
            return self.localMediaObservation(row, inbox: store)
        }) { [weak self, weak owner, weak store] in
            guard let self, let owner, let store else { return false }
            return self.inbox === store && self.receiving(owner, request, generation)
        }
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

    #if os(iOS)
    func avatarRequest(peer: String, room: String?, store: DemoStore) -> ContactAvatarRequest? {
        let epoch = avatarEpoch
        guard avatarConfigured, phase == .connected, inbox === store, appInForeground, canAccessPairingData,
              receptionGeneration != 0, !peer.isEmpty, peer.utf8.count <= 128,
              peer.caseInsensitiveCompare(account) != .orderedSame, !store.isContactRemoved(peer),
              store.contactRemovalAttempt(for: peer) == nil else { return nil }
        let family = ConversationCategory.peerFamily(peer)
        guard family == 3 || family == 4 || (room == nil && family == 2 && peer.hasSuffix("@chatroom")) else { return nil }
        if let room {
            guard room.hasSuffix("@chatroom"), store.knownGroupChat(room) != nil,
                  let roster = store.roster(for: room), roster.complete,
                  roster.members.contains(where: { $0.id == account }),
                  roster.members.contains(where: { $0.id == peer }) else { return nil }
        } else {
            guard store.canMessageIdentity(peer) else { return nil }
        }
        return .init(key: .init(peer: peer, room: room), epoch: epoch)
    }

    private func decodeAvatar(_ pixels: Data) -> UIImage? {
        guard let image = UIImage(data: pixels), image.size.width > 0, image.size.height > 0,
              image.size.width <= 256, image.size.height <= 256 else { return nil }
        return image
    }

    func cachedAvatar(_ avatar: ContactAvatarRequest, store: DemoStore) -> UIImage? {
        let key = avatar.key
        guard avatarRequest(peer: key.peer, room: key.room, store: store) == avatar else { return nil }
        if let image = avatarCache.get(key, at: .now)?.value { return image }
        guard let stored = avatarDiskCache?.read(key), let image = decodeAvatar(stored.pixels) else { return nil }
        if stored.refreshAfter > 0 {
            avatarCache.put(image, for: key, at: .now, lifetime: .seconds(stored.refreshAfter))
        }
        return image
    }

    func loadAvatar(_ avatar: ContactAvatarRequest, store: DemoStore) async -> (image: UIImage?, refreshAfter: Duration) {
        let key = avatar.key
        let retry = ContactAvatarDiskCache.retryInterval
        func currentAvatar() -> Bool {
            !Task.isCancelled && avatarRequest(peer: key.peer, room: key.room, store: store) == avatar
        }
        let deadline = ContinuousClock.now + .seconds(16)
        while currentAvatar() {
            let now = ContinuousClock.now
            if let cached = avatarCache.get(key, at: now) {
                return (cached.value, max(.seconds(1), now.duration(to: cached.expires)))
            }
            if !avatarInFlight && !syncing && activeScopedSends == 0 &&
                store.directoryStatus != .loading && !updatingContactChanges &&
                !updatingDirectoryNames && !updatingConversationMetadata && voiceDisplay == nil { break }
            guard ContinuousClock.now < deadline else { return (nil, .seconds(30)) }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard currentAvatar(), let owner = link else { return (nil, retry) }
        avatarInFlight = true
        defer { avatarInFlight = false }
        let lease = self.lease, generation = receptionGeneration
        var command: [String: Any] = ["action": "avatar_preview", "generation": generation, "peer": key.peer]
        if let room = key.room { command["room"] = room }
        let reply = try? await owner.call(command)
        guard receiving(owner, lease, generation), currentAvatar() else { return (nil, retry) }
        if let reply, !acceptsRead(reply, owner: owner, request: lease) { return (nil, retry) }
        if reply?.kind == "avatar_preview", let verified = reply?.avatar, verified.matches(key),
           let image = decodeAvatar(verified.pixels) {
            try? avatarDiskCache?.write(verified.pixels, for: key)
            let refresh: Duration = .seconds(key.room == nil ? ContactAvatarDiskCache.refreshInterval : 900)
            avatarCache.put(image, for: key, at: .now, lifetime: refresh)
            return (image, refresh)
        }
        // Keep showing a cached thumbnail during transient failures.
        let delay: Duration = reply?.error == "busy" ? .seconds(15) : retry
        avatarCache.put(nil, for: key, at: .now, lifetime: delay)
        return (nil, delay)
    }

    func channelsCoverRequest(_ key: MessageKey, in store: DemoStore) -> ChannelsCoverRequest? {
        let epoch = avatarEpoch
        guard channelsCoverConfigured, phase == .connected, inbox === store, appInForeground,
              receptionGeneration != 0, store.channelsCoverEvidence(for: key) != nil else { return nil }
        return .init(key: key, epoch: epoch)
    }

    func loadChannelsCover(_ cover: ChannelsCoverRequest, store: DemoStore, permits: () -> Bool) async -> UIImage? {
        let key = cover.key
        func currentCover() -> Bool {
            !Task.isCancelled && permits() && channelsCoverRequest(key, in: store) == cover
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while currentCover() {
            if let cached = channelsCoverCache.get(key, at: .now) { return cached.value }
            guard channelsCoverBudget > 0 else { return nil }
            if !avatarInFlight, !syncing, activeScopedSends == 0, !updatingContactChanges,
               !updatingDirectoryNames, !updatingConversationMetadata, automaticMediaTask == nil,
               voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil { break }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard currentCover(), let owner = link, let packet = store.channelsCoverEvidence(for: key) else { return nil }
        avatarInFlight = true
        channelsCoverBudget -= 1
        defer { avatarInFlight = false }
        let lease = self.lease, generation = receptionGeneration
        let reply = try? await owner.call([
            "action": "channels_cover", "generation": generation, "media": pictureLookup(key, packet: packet)
        ])
        guard receiving(owner, lease, generation), currentCover(), store.channelsCoverEvidence(for: key) == packet else { return nil }
        if let reply, !acceptsRead(reply, owner: owner, request: lease) { return nil }
        let image: UIImage?
        if reply?.kind == "channels_cover", let received = reply?.channelsCover, received.matches(key),
           let decoded = UIImage(data: received.pixels), decoded.size.width > 0, decoded.size.height > 0,
           decoded.size.width <= 512, decoded.size.height <= 512 {
            image = decoded
        } else {
            image = nil
        }
        channelsCoverCache.put(image, for: key, at: .now)
        return image
    }
    #endif

    var incomingCallNotice: ForegroundCallNotices.Notice? { callNotices.active }
    var incomingConference: ForegroundCallNotices.Conference? { callNotices.conference }

    func conferenceChat(_ notice: ForegroundCallNotices.Conference) -> Chat? {
        guard appInForeground, phase == .connected, notice == incomingConference,
              notice.deadline > .now else { return nil }
        return inbox?.knownGroupChat(notice.groupID)
    }

    func conferenceCallerName(_ notice: ForegroundCallNotices.Conference) -> String? {
        guard notice == incomingConference, let inbox, !inbox.isContactRemoved(notice.caller) else { return nil }
        return inbox.snapshot.directory?.contacts[notice.caller]?.displayName
    }

    func incomingCallName(_ notice: ForegroundCallNotices.Notice) -> String {
        guard notice == callNotices.active, let inbox, !inbox.isContactRemoved(notice.caller),
              let name = inbox.snapshot.directory?.contacts[notice.caller]?.displayName else { return String(localized: "微信来电") }
        return name
    }

    func hideIncomingCallNotice(_ id: String) {
        guard callNotices.active?.id == id else { return }
        callNotices.hide(id: id)
        scheduleCallNoticeExpiry()
    }

    func hideConferenceNotice(_ notice: ForegroundCallNotices.Conference) {
        guard notice == incomingConference else { return }
        callNotices.hideConference(id: notice.id)
        scheduleCallNoticeExpiry()
    }

    func clearCallActionNotice() { callActionNotice = nil }

    #if os(iOS)
    func prepareCallMicrophone() async {
        guard voiceAnswerConfigured, voiceDisplay == nil else { return }
        callMicAllowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }

    func prepareCallCamera() async {
        guard voiceAnswerConfigured, voiceDisplay == nil else { return }
        callCameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
    }

    func voiceDialSelection(for chat: Chat, in store: DemoStore) -> VoiceDialSelection? {
        guard voiceAnswerConfigured, callMicAllowed, appInForeground, phase == .connected,
              voiceDisplay == nil, decliningCall == nil, incomingCallNotice == nil,
              inbox === store, !chat.group, !chat.isFileTransfer, chat.id.lowercased() != account.lowercased(),
              ContactRemarkSnapshot.validPeer(chat.id), !chat.id.contains("@"),
              store.snapshot.directory?.identities.contains(chat.id) == true,
              store.canMessageIdentity(chat.id) else { return nil }
        return .init(generation: lease, account: account, peer: chat.id, name: store.currentTitle(chat))
    }

    func dialVoice(_ selection: VoiceDialSelection, for chat: Chat, in store: DemoStore, video: Bool = false,
                   reviewedID: String? = nil, admit: @escaping () -> Bool = { true }) {
        guard voiceDialSelection(for: chat, in: store) == selection,
              AVAudioApplication.shared.recordPermission == .granted, let owner = link else { return }
        let id = reviewedID ?? VoiceDialSelection.operationID()
        launchVoice(id: id, name: selection.name, outgoing: true, video: video, directPeer: selection.peer, owner: owner) { [weak self] in
            guard let self, self.inbox === store, selection.generation == self.lease,
                  selection.account == self.account, selection.peer == chat.id,
                  selection.name == store.currentTitle(chat), self.incomingCallNotice == nil,
                  store.snapshot.directory?.identities.contains(selection.peer) == true,
                  store.canMessageIdentity(selection.peer), admit() else { return nil }
            return ["action":"dial_voice_call", "peer":selection.peer, "confirmed_peer":chat.id, "video":video]
        }
    }

    func answerIncomingVoice(_ call: ForegroundCallNotices.Notice, admit: @escaping () -> Bool = { true }) {
        guard voiceAnswerConfigured, callMicAllowed, AVAudioApplication.shared.recordPermission == .granted,
              call == callNotices.active, call.canAnswer, call.deadline > .now,
              voiceDisplay == nil, decliningCall == nil, let owner = link else { return }
        launchVoice(id: call.id, name: incomingCallName(call), outgoing: false, video: call.video, directPeer: call.caller, owner: owner) { [weak self] in
            guard let self, self.callNotices.active == call, call.deadline > .now, admit() else { return nil }
            return ["action":"answer_call", "caller":call.caller, "video":call.video]
        }
    }

    func canJoinConference(_ invite: ForegroundCallNotices.Conference) -> Bool {
        invite.canJoin && voiceAnswerConfigured && callMicAllowed && voiceDisplay == nil &&
            decliningCall == nil && incomingCallNotice == nil && conferenceChat(invite) != nil
    }

    func canStartGroupVoice(_ chat: Chat, in store: DemoStore) -> Bool {
        voiceAnswerConfigured && callMicAllowed && voiceDisplay == nil && decliningCall == nil &&
            incomingCallNotice == nil && !hasGroupVoiceInvitation(chat.id) && groupVoiceTarget(chat, in: store)
    }

    private func hasGroupVoiceInvitation(_ id: String) -> Bool {
        callNotices.conferences.contains { $0.groupID == id && $0.deadline > .now }
    }

    private func groupVoiceTarget(_ chat: Chat, in store: DemoStore) -> Bool {
        appInForeground && phase == .connected && inbox === store && chat.group &&
            chat.id.utf8.count <= 128 && store.knownGroupChat(chat.id) != nil
    }

    var groupVoiceInviteChat: Chat? {
        guard let call = voiceDisplay, call.phase == .ready, call.pendingInvite == nil, !call.invitationsHeld,
              let id = call.conferenceGroup, let inbox, let chat = inbox.knownGroupChat(id),
              groupVoiceTarget(chat, in: inbox) else { return nil }
        return chat
    }

    func groupVoiceCandidates(for chat: Chat, in store: DemoStore, callID: String? = nil) -> [GroupMember] {
        guard groupVoiceTarget(chat, in: store) else { return [] }
        let exclude = callID != nil && voiceDisplay?.id == callID ? voiceDisplay?.invitedMembers ?? [] : []
        return GroupVoiceSelection.candidates(in: store.roster(for: chat.id), group: chat.id, account: account)
            .filter { !exclude.contains($0.id.lowercased()) }
    }

    func canPickGroupVoice(_ chat: Chat, in store: DemoStore, callID: String?) -> Bool {
        if let callID {
            return voiceDisplay?.id == callID && inbox === store && groupVoiceInviteChat?.id == chat.id
        }
        return canStartGroupVoice(chat, in: store)
    }

    func groupVoiceSelection(_ ids: Set<String>, for chat: Chat, in store: DemoStore, callID: String? = nil) -> GroupVoiceSelection? {
        guard canPickGroupVoice(chat, in: store, callID: callID),
              let members = GroupVoiceSelection.selected(ids, from: groupVoiceCandidates(for: chat, in: store, callID: callID)) else { return nil }
        return .init(generation: lease, account: account, group: chat.id, name: store.currentTitle(chat), members: members, callID: callID)
    }

    func startGroupVoice(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore, video: Bool = false,
                         reviewedID: String? = nil, admit: @escaping () -> Bool = { true }) {
        let ids = Set(confirmed.members.map(\.id))
        guard groupVoiceSelection(ids, for: chat, in: store) == confirmed,
              AVAudioApplication.shared.recordPermission == .granted, let owner = link else { return }
        launchVoice(id: reviewedID ?? VoiceDialSelection.operationID(), name: confirmed.name, outgoing: true,
                    video: video, conferenceGroup: confirmed.group,
                    initialInvitees: Set(ids.map { $0.lowercased() }), owner: owner) { [weak self] in
            guard let self, self.groupVoiceTarget(chat, in: store),
                  self.lease == confirmed.generation, self.account == confirmed.account,
                  chat.id == confirmed.group, store.currentTitle(chat) == confirmed.name,
                  self.incomingCallNotice == nil, !self.hasGroupVoiceInvitation(chat.id),
                  GroupVoiceSelection.selected(ids, from: self.groupVoiceCandidates(for: chat, in: store)) == confirmed.members,
                  admit()
            else { return nil }
            return ["action":"create_conference", "group":confirmed.group, "invitees":confirmed.members.map(\.id), "video":video]
        }
    }

    func inviteGroupVoiceMembers(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore) async {
        _ = await submitGroupVoiceInvitation(confirmed, for: chat, in: store, reviewedID: nil, admit: { true })
    }

    private func submitGroupVoiceInvitation(_ confirmed: GroupVoiceSelection, for chat: Chat, in store: DemoStore,
                                            reviewedID: String?, admit: () -> Bool) async -> Bool {
        guard let callID = confirmed.callID, let owner = link else { return false }
        let request = lease, generation = receptionGeneration
        let members = confirmed.members.map(\.id)
        await yieldAutomaticMedia()
        guard receiving(owner, request, generation),
              groupVoiceSelection(Set(members), for: chat, in: store, callID: callID) == confirmed, admit()
        else { return false }
        let id = reviewedID ?? VoiceDialSelection.operationID()
        guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)) else { return false }
        do {
            guard try callActionJournal().reserve(id, now: now) else { return false }
        } catch {
            callActionNotice = String(localized: "无法保存本机确认，未提交邀请。")
            return false
        }
        voiceDisplay?.pendingInvite = id
        voiceDisplay?.pendingInviteDeadline = .now.advanced(by: .seconds(45))
        callActionNotice = nil
        let reply = try? await owner.call(["action":"invite_conference_members", "generation":generation,
            "account":confirmed.account, "id":id, "call_id":callID, "group":confirmed.group,
            "invitees":members, "created_at":now])
        guard receiving(owner, request, generation), voiceDisplay?.id == callID else { return true }
        if reply?.kind == "conference_invite_not_submitted", voiceDisplay?.pendingInvite == id {
            voiceDisplay?.pendingInvite = nil
            voiceDisplay?.pendingInviteDeadline = nil
            callActionNotice = String(localized: "未提交群通话邀请。")
        } else {
            // If the immediate reply was lost, only a receipt from this call
            // can settle the operation. Never send it again.
            voiceDisplay?.invitedMembers.formUnion(members.map { $0.lowercased() })
        }
        return true
    }

    func joinConference(_ invite: ForegroundCallNotices.Conference, video: Bool = false, admit: @escaping () -> Bool = { true }) {
        guard canJoinConference(invite), AVAudioApplication.shared.recordPermission == .granted,
              let chat = conferenceChat(invite), let inbox, let owner = link else { return }
        let name = inbox.currentTitle(chat)
        launchVoice(id: invite.id, name: name, outgoing: false, video: video, conferenceGroup: chat.id, owner: owner) { [weak self] in
            guard let self, self.inbox === inbox, self.incomingCallNotice == nil,
                  let current = self.conferenceChat(invite), current.id == chat.id,
                  inbox.currentTitle(current) == name, admit() else { return nil }
            return ["action":"join_conference", "group":chat.id, "caller":invite.caller, "video":video]
        }
    }

    private func launchVoice(id: String, name: String, outgoing: Bool, video: Bool, directPeer: String? = nil, conferenceGroup: String? = nil,
                             initialInvitees: Set<String> = [], owner: NativeLink,
                             prepare: @escaping @MainActor () -> [String: Any]?) {
        let generation = receptionGeneration, request = lease
        guard receiving(owner, request, generation) else { return }
        voiceDisplay = .init(id: id, name: name, outgoing: outgoing, video: video, directPeer: directPeer,
                             conferenceGroup: conferenceGroup, invitedMembers: initialInvitees)
        callActionNotice = nil
        voiceTask = Task { @MainActor [weak self, owner] in
            guard let self else { return }
            defer {
                if self.lease == request && self.receptionGeneration == generation {
                    self.voiceAudio.stop()
                    self.stopCallVideo()
                    self.voiceDisplay = nil
                    self.voiceTask = nil
                    if self.backgroundPictureInPictureCallID == id && !self.appInForeground {
                        self.retire(as: .idle)
                    }
                }
            }
            await self.yieldAutomaticMedia()
            guard self.receiving(owner, request, generation), self.voiceDisplay?.phase == .connecting,
                  AVAudioApplication.shared.recordPermission == .granted else { return }
            guard var input = prepare() else {
                self.callActionNotice = VoiceCallReceipt.Phase.notSubmitted.title
                return
            }
            do {
                let journal = try self.callActionJournal()
                guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)),
                      try journal.reserve(id, now: now) else {
                    self.callActionNotice = String(localized: "本次通话暂不可处理，不会重复提交。")
                    return
                }
                if outgoing { input["created_at"] = now }
            } catch {
                self.callActionNotice = String(localized: "无法保存本机确认，未提交通话请求。")
                return
            }
            if conferenceGroup != nil {
                if let notice = self.incomingConference, notice.id == id { self.hideConferenceNotice(notice) }
            } else if !outgoing { self.hideIncomingCallNotice(id) }
            input["id"] = id
            input["account"] = self.account
            input["generation"] = generation
            await self.runVoiceCall(id, input: input, owner: owner, request: request, generation: generation)
        }
    }

    func mcpVoiceState(thread: String, store: DemoStore) -> LocalMCPVoiceState? {
        guard voiceAnswerConfigured, shortcutDraftScope(store: store) != nil, store.localCallChat(thread) != nil else { return nil }
        var state = LocalMCPVoiceState()
        if let call = voiceDisplay, (call.conferenceGroup ?? call.directPeer) == thread {
            state.call = call.id
            state.phase = call.phase
            state.canInvite = call.outgoing && groupVoiceInviteChat?.id == thread
        }
        if let notice = incomingConference, notice.canJoin, conferenceChat(notice)?.id == thread {
            state.invitation = notice.id
        }
        if let notice = incomingCallNotice, voiceDisplay == nil, decliningCall == nil,
           currentReviewedIncomingCall(notice, thread: thread, store: store) {
            state.incoming = notice
        }
        return state
    }

    func currentReviewedIncomingCall(_ notice: ForegroundCallNotices.Notice, thread: String, store: DemoStore) -> Bool {
        voiceAnswerConfigured && shortcutDraftScope(store: store) != nil && store.localCallChat(thread)?.group == false &&
            notice == incomingCallNotice && notice.caller == thread && !notice.video && notice.deadline > .now
    }

    func performMCPVoice(_ action: LocalMCPVoiceAction, operation: String, scope: UUID, store: DemoStore,
                         permitted: @escaping () -> Bool) async -> LocalMCPVoiceHandoff {
        guard CallDeclineJournal.valid(operation), !Task.isCancelled, permitted(),
              shortcutDraftScope(store: store) == scope, let chat = store.localCallChat(action.thread),
              let state = mcpVoiceState(thread: action.thread, store: store) else { return .notSubmitted }
        let admit = { [weak self] in
            guard !Task.isCancelled, permitted(), self?.shortcutDraftScope(store: store) == scope else { return false }
            return store.reserveReviewedCall(operation, thread: action.thread)
        }
        switch action.intent {
        case .dial:
            guard let selected = voiceDialSelection(for: chat, in: store) else { return .notSubmitted }
            dialVoice(selected, for: chat, in: store, reviewedID: operation, admit: admit)
            return voiceDisplay?.id == operation ? .handedOff : .notSubmitted
        case .answer(let notice):
            guard action.permitsIncoming(state.incoming) else { return .notSubmitted }
            answerIncomingVoice(notice, admit: { [weak self] in
                guard let self, self.currentReviewedIncomingCall(notice, thread: action.thread, store: store)
                else { return false }
                return admit()
            })
            return voiceDisplay?.id == notice.id ? .handedOff : .notSubmitted
        case .decline(let notice):
            guard action.permitsIncoming(state.incoming) else { return .notSubmitted }
            let result = await declineIncomingCall(notice, admit: {
                self.currentReviewedIncomingCall(notice, thread: action.thread, store: store) && admit()
            })
            return .declined(result)
        case .start(let members):
            guard let selected = groupVoiceSelection(Set(members), for: chat, in: store) else { return .notSubmitted }
            startGroupVoice(selected, for: chat, in: store, reviewedID: operation, admit: admit)
            return voiceDisplay?.id == operation ? .handedOff : .notSubmitted
        case .join(let id):
            guard state.invitation == id, let invite = incomingConference, invite.id == id, canJoinConference(invite)
            else { return .notSubmitted }
            joinConference(invite, admit: admit)
            return voiceDisplay?.id == id ? .handedOff : .notSubmitted
        case .invite(let id, let members):
            guard state.call == id, state.canInvite,
                  let selected = groupVoiceSelection(Set(members), for: chat, in: store, callID: id) else { return .notSubmitted }
            return await submitGroupVoiceInvitation(selected, for: chat, in: store, reviewedID: operation, admit: admit)
                ? .handedOff : .notSubmitted
        case .hangup(let id):
            guard state.call == id, let call = voiceDisplay, call.id == id, call.phase != .ending, !call.phase.terminal,
                  let owner = link, admit() else { return .notSubmitted }
            markVoiceEnding()
            _ = try? await owner.call(["action":"end_voice_call", "generation":receptionGeneration, "id":id])
            return .handedOff
        }
    }

    private func runVoiceCall(_ id: String, input: [String: Any], owner: NativeLink, request: UUID,
                              generation: UInt64) async {
        let initial = try? await owner.call(input)
        guard receiving(owner, request, generation) else { return }
        guard initial?.kind == "voice_call", let receipt = initial?.voiceCall, receipt.id == id else {
            callActionNotice = VoiceCallReceipt.Phase.unconfirmed.title
            _ = try? await owner.call(["action":"end_voice_call", "generation":generation, "id":id])
            return
        }
        if receipt.phase.terminal {
            callActionNotice = receipt.phase.title
            return
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(65 * 60))
        while ownsCallMedia(owner, request, generation, id), ContinuousClock.now < limit {
            let state = try? await owner.call(["action":"voice_call_state", "generation":generation, "id":id])
            guard ownsCallMedia(owner, request, generation, id) else { return }
            if state?.error == "busy" {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                continue
            }
            guard state?.kind == "voice_call", let reply = state?.voiceCall, reply.id == id else {
                callActionNotice = VoiceCallReceipt.Phase.unconfirmed.title
                break
            }
            var inviteNotice: String?
            if let result = reply.inviteResult, result.id == voiceDisplay?.pendingInvite {
                voiceDisplay?.pendingInvite = nil
                voiceDisplay?.pendingInviteDeadline = nil
                switch result.status {
                case .reported:
                    inviteNotice = result.summary.map { String(localized: "call.invite.result", defaultValue: "邀请结果：\($0.text)") }
                case .notSubmitted: inviteNotice = String(localized: "邀请未提交，群成员或通话状态已变化。")
                case .unconfirmed:
                    voiceDisplay?.invitationsHeld = true
                    inviteNotice = String(localized: "邀请结果未确认，本次通话不会再次发送邀请。")
                }
                callActionNotice = inviteNotice
            } else if let deadline = voiceDisplay?.pendingInviteDeadline, deadline <= .now {
                voiceDisplay?.pendingInvite = nil
                voiceDisplay?.pendingInviteDeadline = nil
                voiceDisplay?.invitationsHeld = true
                callActionNotice = String(localized: "邀请结果未确认，本次通话不会再次发送邀请。")
            }
            if reply.phase.terminal {
                let group = voiceDisplay?.conference == true
                let status = group && reply.phase == .noAnswer ? String(localized: "没有成员加入，群通话已结束。") : reply.phase.title
                if voiceDisplay?.pendingInvite != nil { inviteNotice = String(localized: "最后一批邀请未确认。") }
                callActionNotice = [status, reply.invitationSummary?.text, inviteNotice].compactMap { $0 }.joined(separator: " ")
                return
            }
            voiceDisplay?.invitationSummary = reply.invitationSummary
            voiceDisplay?.relayReview = (isPhoneDirectSetup && reply.relayReview?.valid == true) ? reply.relayReview : nil
            if voiceDisplay?.roster != reply.roster {
                voiceDisplay?.roster = reply.roster
            }
            let phase = voiceDisplay?.phase
            if reply.phase == .ready, phase == .connecting || phase == .ringing {
                let port = await owner.takeCallAudio(id, generation: generation)
                guard receiving(owner, request, generation), voiceDisplay?.phase != .ending else {
                    port?.stop()
                    continue
                }
                do {
                    guard let port else { throw CallAudioIssue.unavailable }
                    try voiceAudio.startDuplex(using: port)
                    voiceDisplay?.phase = .ready
                    if voiceDisplay?.video == true {
                        if let group = voiceDisplay?.conferenceGroup {
                            await startConferenceVideo(id: id, group: group, owner: owner, request: request, generation: generation)
                        } else {
                            await startCallVideo(id: id, owner: owner, request: request, generation: generation)
                        }
                    }
                } catch {
                    port?.stop()
                    callActionNotice = String(localized: "无法开启本机通话音频，正在结束通话。")
                    break
                }
            } else if reply.phase == .ringing, phase == .connecting {
                voiceDisplay?.phase = .ringing
            } else if reply.phase == .connecting, phase == .ringing {
                voiceDisplay?.phase = .connecting
            } else if reply.phase == .ending {
                voiceAudio.stop()
                stopCallVideo()
                voiceDisplay?.phase = .ending
            }
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
        }
        if ownsCallMedia(owner, request, generation, id) {
            voiceAudio.stop()
            stopCallVideo()
            _ = try? await owner.call(["action":"end_voice_call", "generation":generation, "id":id])
        }
    }

    func approveCallRelay(_ review: CallRelayReview, callID: String) async {
        guard isPhoneDirectSetup, review.valid, let call = voiceDisplay, call.id == callID,
              call.relayReview == review, call.sentRelayReviewID == nil,
              call.phase == .connecting || call.phase == .ringing,
              let owner = link, AVAudioApplication.shared.recordPermission == .granted else { return }
        let request = lease, generation = receptionGeneration
        guard receiving(owner, request, generation) else { return }
        voiceDisplay?.sentRelayReviewID = review.id
        let result = try? await owner.call(["action": "approve_call_relay", "generation": generation,
                                           "account": account, "id": callID, "ticket": review.id, "endpoint": review.endpoint])
        guard receiving(owner, request, generation), voiceDisplay?.id == callID else { return }
        if result?.kind == "call_relay_not_approved" {
            callActionNotice = String(localized: "中继确认已失效。小而美不会改用其他地址。")
        }
    }

    func endIncomingVoice() {
        guard let call = voiceDisplay, call.phase != .ending, let owner = link else { return }
        if !appInForeground, backgroundPictureInPictureCallID == call.id {
            // The system may suspend immediately after the window goes away.
            // Stop local capture and revoke the owner now, not after a reply.
            retire(as: .idle)
            return
        }
        markVoiceEnding()
        let generation = receptionGeneration
        Task { _ = try? await owner.call(["action":"end_voice_call", "generation":generation, "id":call.id]) }
    }

    private func markVoiceEnding() {
        voiceAudio.stop()
        stopCallVideo()
        voiceDisplay?.phase = .ending
    }

    func toggleVoiceMute() {
        guard let call = voiceDisplay, call.phase == .ready,
              voiceAudio.mute(!call.muted) else { return }
        voiceDisplay?.muted.toggle()
        if !call.conference { cameraPort?.updateMic(call.muted) }
    }

    func toggleCallPlayback(for id: String) {
        guard let call = voiceDisplay, call.id == id, call.phase == .ready,
              appInForeground, voiceAudio.mutePlayback(!call.playbackMuted) else { return }
        voiceDisplay?.playbackMuted.toggle()
    }

    func callMemberName(_ member: CallRosterSnapshot.Member, for call: VoiceCallDisplay) -> String {
        guard voiceDisplay?.id == call.id, let inbox, let group = call.conferenceGroup,
              !inbox.isContactRemoved(member.contactId) else { return String(localized: "call.member.number", defaultValue: "成员 \(member.memberId)") }
        let name = inbox.roster(for: group)?.members.first {
            $0.id == member.contactId && $0.displayName != member.contactId
        }?.displayName ?? inbox.snapshot.directory?.contacts[member.contactId]?.displayName
        return name.flatMap { $0 == member.contactId ? nil : $0 } ?? String(localized: "call.member.number", defaultValue: "成员 \(member.memberId)")
    }

    func toggleCallCamera() {
        guard let call = voiceDisplay, call.video, call.phase == .ready, appInForeground,
              let port = cameraPort, port.cameraCodec != nil else { return }
        if cameraWanted {
            turnOffCamera(notice: nil)
            return
        }
        guard callCameraAllowed, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            callActionNotice = String(localized: "请先在授权连接页或系统设置允许使用镜头。")
            return
        }
        guard port.requestCamera(true, mic: !call.muted) else {
            callCameraStatus = .failed
            return
        }
        cameraWanted = true
        callCameraStatus = .waiting
        callActionNotice = nil
    }

    func callCameraInterrupted(_ session: AVCaptureSession?) {
        guard let session, session === callCameraPreview, cameraWanted else { return }
        turnOffCamera(notice: String(localized: "摄像头已中断，已停止发送本机画面。"))
    }

    private func turnOffCamera(notice: String?) {
        // Revoke in Rust before awaiting the device or the SwitchAV reply.
        if cameraWanted {
            _ = cameraPort?.requestCamera(false, mic: voiceDisplay?.muted == false)
        }
        cameraWanted = false
        callCamera?.stop()
        callCamera = nil
        callCameraPreview = nil
        cameraGeneration = 0
        cameraSupportsPictureInPicture = false
        callCameraStatus = cameraPort?.cameraCodec == nil ? .unavailable : .off
        if let notice { callActionNotice = notice }
    }

    private func observeCamera(_ port: CallVideoPort, id: String, owner: NativeLink,
                               request: UUID, foreground: UInt64) {
        let status = port.cameraStatus
        if status == 0 {
            if cameraWanted || callCamera != nil {
                cameraWanted = false // the relay gate has already revoked it
                turnOffCamera(notice: String(localized: "视频能力已变化，本机画面已停止。"))
            }
            if callCameraStatus != .unavailable { callCameraStatus = .unavailable }
            return
        }
        if status == 4 {
            if callCameraStatus != .failed {
                cameraWanted = false
                turnOffCamera(notice: String(localized: "镜头状态未获确认，本机画面已停止。"))
                callCameraStatus = .failed
            }
            return
        }
        guard cameraWanted, status == 3, callCamera == nil, let codec = port.cameraCodec else { return }
        let generation = port.cameraGeneration
        guard generation != 0 else { return }
        let capture = CallCameraCapture(port: port, generation: generation, codec: codec, ready: { [weak self] supportsPictureInPicture in
            Task { @MainActor in
                guard let self, self.ownsCallMedia(owner, request, foreground, id),
                      self.cameraGeneration == generation, self.voiceDisplay?.id == id else { return }
                self.cameraSupportsPictureInPicture = supportsPictureInPicture
                self.callCameraStatus = .on
            }
        }) { [weak self] in
            Task { @MainActor in
                guard let self, self.ownsCallMedia(owner, request, foreground, id),
                      self.cameraGeneration == generation, self.voiceDisplay?.id == id else { return }
                self.turnOffCamera(notice: String(localized: "本机镜头无法启动或编码，未继续发送。"))
                self.callCameraStatus = .failed
            }
        }
        cameraGeneration = generation
        callCamera = capture
        callCameraPreview = capture.session
        capture.start()
    }

    private func startCallVideo(id: String, owner: NativeLink, request: UUID, generation: UInt64) async {
        let port = await owner.takeCallVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready,
              voiceDisplay?.video == true else { return }
        let receiver = CallVideoReceiver()
        callVideoReceiver = receiver
        guard let port else { return }
        cameraPort = port
        callCameraStatus = port.cameraCodec == nil ? .unavailable : .off
        videoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.ownsCallMedia(owner, request, generation, id), self.voiceDisplay?.phase == .ready,
                  self.voiceDisplay?.id == id, self.callVideoReceiver === receiver {
                self.observeCamera(port, id: id, owner: owner, request: request, foreground: generation)
                self.refreshCallVideoIfNeeded(port)
                for _ in 0..<3 {
                    guard self.appInForeground || self.systemPictureInPicture != nil else { break }
                    guard let frame = port.next() else { break }
                    do {
                        try await receiver.render(frame, inline: self.appInForeground, pictureInPicture: self.systemPictureInPicture) {
                            self.ownsCallMedia(owner, request, generation, id) && self.callVideoReceiver === receiver &&
                                self.voiceDisplay?.phase == .ready && self.voiceDisplay?.id == id
                        }
                        if !self.callHasPicture { self.callHasPicture = true }
                        // Only wire orientation 1's documented CW quarter-turn.
                        let rotated = frame.orientation == 1
                        if self.callVideoRotated != rotated { self.callVideoRotated = rotated }
                    } catch is CancellationError {
                        return
                    } catch {
                        receiver.clear()
                        self.systemPictureInPicture?.clearVideo(requestKeyframe: false)
                        self.callHasPicture = false
                        port.resync()
                        break
                    }
                }
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            }
        }
    }

    func focusConferenceVideo(_ ticket: UInt32) {
        guard voiceDisplay?.phase == .ready, voiceDisplay?.conference == true,
              conferenceVideoChoices.contains(where: { $0.id == ticket }),
              conferenceVideoFocus != ticket else { return }
        conferenceVideoFocus = ticket
        clearCallVideoSurface()
    }

    private func startConferenceVideo(id: String, group: String, owner: NativeLink, request: UUID, generation: UInt64) async {
        let grid = await owner.takeConferenceVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready else { return }
        let send = await owner.takeCallVideo(id, generation: generation)
        guard receiving(owner, request, generation), voiceDisplay?.id == id, voiceDisplay?.phase == .ready else { return }
        conferenceVideoUnavailable = grid == nil
        cameraPort = send
        callCameraStatus = send?.cameraCodec == nil ? .unavailable : .off
        videoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var tickets: [UInt32] = []
            var selected: UInt32?
            var port: CallVideoPort?
            while self.ownsCallMedia(owner, request, generation, id), self.voiceDisplay?.id == id,
                  self.voiceDisplay?.phase == .ready {
                if let send { self.observeCamera(send, id: id, owner: owner, request: request, foreground: generation) }
                let latest = grid?.tickets() ?? []
                let failed = grid?.failed ?? true
                if self.conferenceVideoUnavailable != failed { self.conferenceVideoUnavailable = failed }
                if latest != tickets {
                    tickets = latest
                    let names = self.inbox?.roster(for: group)?.members
                    self.conferenceVideoChoices = latest.enumerated().compactMap { offset, ticket in
                        guard let identity = grid?.identity(ticket) else { return nil }
                        let name = names?.first(where: { $0.id == identity && $0.displayName != identity })?.displayName
                            ?? self.inbox?.snapshot.directory?.contacts[identity]?.displayName
                        let label = name.flatMap { $0 == identity ? nil : $0 } ?? String(localized: "call.member.number", defaultValue: "成员 \(offset + 1)")
                        return .init(id: ticket, name: label)
                    }
                    if self.conferenceVideoFocus.map({ !latest.contains($0) }) ?? true {
                        self.conferenceVideoFocus = self.conferenceVideoChoices.first?.id
                    }
                }
                if selected != self.conferenceVideoFocus || port?.active == false {
                    selected = self.conferenceVideoFocus
                    port = selected.flatMap { grid?.track($0) }
                    self.clearCallVideoSurface()
                    if port != nil { self.callVideoReceiver = CallVideoReceiver() }
                }
                if let selected, let port, let receiver = self.callVideoReceiver {
                    self.refreshCallVideoIfNeeded(port)
                    for _ in 0..<3 {
                        guard self.appInForeground || self.systemPictureInPicture != nil else { break }
                        guard let frame = port.next() else { break }
                        do {
                            try await receiver.render(frame, inline: self.appInForeground, pictureInPicture: self.systemPictureInPicture) {
                                port.active && self.ownsCallMedia(owner, request, generation, id) &&
                                    self.voiceDisplay?.id == id && self.voiceDisplay?.phase == .ready &&
                                    self.conferenceVideoFocus == selected && self.callVideoReceiver === receiver
                            }
                            if !self.callHasPicture { self.callHasPicture = true }
                            if self.callVideoRotated != (frame.orientation == 1) {
                                self.callVideoRotated = frame.orientation == 1
                            }
                        } catch is CancellationError {
                            if Task.isCancelled { return }
                            break
                        } catch {
                            receiver.clear()
                            self.systemPictureInPicture?.clearVideo(requestKeyframe: false)
                            self.callHasPicture = false
                            port.resync()
                            break
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            }
        }
    }

    private func clearCallVideoSurface() {
        callVideoReceiver?.clear()
        systemPictureInPicture?.clearVideo()
        callVideoReceiver = nil
        callHasPicture = false
        callVideoRotated = false
    }

    private func refreshCallVideoIfNeeded(_ port: CallVideoPort) {
        let pipNeedsKeyframe = systemPictureInPicture?.takeKeyframeRequest() == true
        if resumeInlineVideo || pipNeedsKeyframe {
            resumeInlineVideo = false
            port.resync()
        }
    }

    private func stopCallVideo() {
        let pip = systemPictureInPicture
        systemPictureInPicture = nil
        pictureInPictureCallID = nil
        resumeInlineVideo = false
        pip?.invalidate()
        turnOffCamera(notice: nil)
        cameraPort = nil
        callCameraStatus = .unavailable
        videoTask?.cancel()
        videoTask = nil
        clearCallVideoSurface()
        conferenceVideoChoices = []
        conferenceVideoFocus = nil
        conferenceVideoUnavailable = false
    }
    #endif

    private func callActionJournal() throws -> CallDeclineJournal {
        let path = try DiskInbox.appSupport(for: account).url.deletingPathExtension()
            .appendingPathExtension("call-actions-v1.json")
        return .init(account: account, disk: DiskInbox(url: path))
    }

    func declineIncomingCall(_ confirmed: ForegroundCallNotices.Notice) async {
        _ = await declineIncomingCall(confirmed, admit: { true })
    }

    private func declineIncomingCall(_ confirmed: ForegroundCallNotices.Notice, admit: () -> Bool) async -> CallDeclineOutcome {
        guard confirmed == callNotices.active, confirmed.canDecline, installation != nil,
              confirmed.deadline > .now, decliningCall == nil, let owner = link else { return .notSubmitted }
        let request = lease
        let generation = receptionGeneration
        guard receiving(owner, request, generation) else { return .notSubmitted }
        decliningCall = confirmed.id
        callActionNotice = nil
        defer { if request == lease && receptionGeneration == generation { decliningCall = nil } }
        await yieldAutomaticMedia()
        guard receiving(owner, request, generation), confirmed == callNotices.active,
              confirmed.deadline > .now, !Task.isCancelled else { return .notSubmitted }
        guard !syncing, activeScopedSends == 0, !updatingContactChanges else {
            callActionNotice = String(localized: "会话正在同步，未提交拒接。")
            return .notSubmitted
        }
        guard admit() else { return .notSubmitted }
        do {
            let journal = try callActionJournal()
            guard let now = UInt64(exactly: Date().timeIntervalSince1970.rounded(.down)),
                  try journal.reserve(confirmed.id, now: now) else {
                hideIncomingCallNotice(confirmed.id)
                callActionNotice = String(localized: "这通邀请已处理或暂不可处理，不会重复提交。")
                return .notSubmitted
            }
        } catch {
            callActionNotice = String(localized: "无法保存本机确认，未提交拒接。")
            return .notSubmitted
        }
        hideIncomingCallNotice(confirmed.id)
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let reply = try? await owner.call([
            "action":"decline_call", "generation": generation,
            "account":account, "id":confirmed.id, "caller":confirmed.caller
        ])
        if reply?.kind == "decline_call", let receipt = reply?.callDecline,
           receipt.account == account, receipt.id == confirmed.id, receipt.caller == confirmed.caller {
            if receiving(owner, request, generation) { callActionNotice = receipt.outcome.title }
            return receipt.outcome
        } else {
            if receiving(owner, request, generation) { callActionNotice = CallDeclineOutcome.unconfirmed.title }
            return .unconfirmed
        }
    }

    private func applyIncomingCallEvents(_ events: [ForegroundCallEvent]) {
        guard !events.isEmpty else { return }
        let now = ContinuousClock.now
        let ringtone = callNotices.apply(events, wall: Date(), at: now)
        scheduleCallNoticeExpiry()
        #if os(iOS)
        if let ringtone { playForegroundCallSoundIfAllowed(ringtone) }
        #endif
    }

    private func showForegroundChatNotice(_ key: MessageKey) {
        foregroundChatNoticeExpiry?.cancel()
        let notice = ForegroundChatNotice(message: key, expires: .now.advanced(by: .seconds(8)))
        foregroundChatNotice = notice
        #if os(iOS)
        playForegroundChatSoundIfAllowed(notice)
        #endif
        foregroundChatNoticeExpiry = Task { [weak self] in
            do { try await Task.sleep(until: notice.expires, clock: .continuous) } catch { return }
            self?.dismissForegroundChatNotice(notice.id)
        }
    }

    #if os(iOS)
    private func playForegroundCallSoundIfAllowed(_ ringtone: ForegroundCallNotices.Ringtone) {
        guard appInForeground, phase == .connected, UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable, voiceDisplay == nil, decliningCall == nil,
              inbox?.permitsForegroundCallSound(ringtone) == true,
              let sound = ForegroundNoticeSound.incomingCall, foregroundCallSoundPacer.take(ringtone) else { return }
        sound.play()
    }

    private func playForegroundChatSoundIfAllowed(_ notice: ForegroundChatNotice) {
        guard appInForeground, phase == .connected, notice.id == foregroundChatNotice?.id,
              UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable,
              voiceDisplay == nil, incomingCallNotice == nil, incomingConference == nil,
              inbox?.permitsForegroundChatSound(notice.message) == true,
              let chime = ForegroundNoticeSound.message, foregroundChatSoundPacer.take(notice.message) else { return }
        chime.play()
    }
    #endif

    func foregroundChatNoticeTarget(_ notice: ForegroundChatNotice) -> (DemoStore, Chat, MessageKey)? {
        guard appInForeground, phase == .connected, notice.id == foregroundChatNotice?.id,
              notice.expires > .now, let inbox,
              let (chat, key) = inbox.foregroundChatAlertTarget(notice.message) else { return nil }
        return (inbox, chat, key)
    }

    func dismissForegroundChatNotice(_ id: UUID? = nil) {
        if let id, foregroundChatNotice?.id != id { return }
        foregroundChatNoticeExpiry?.cancel()
        foregroundChatNoticeExpiry = nil
        foregroundChatNotice = nil
    }

    private func scheduleCallNoticeExpiry() {
        callNoticeExpiry?.cancel()
        callNoticeExpiry = nil
        if let deadline = callNotices.nextDeadline {
            let generation = receptionGeneration
            callNoticeExpiry = Task { @MainActor [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled, self.receptionGeneration == generation else { return }
                self.callNoticeExpiry = nil
                self.callNotices.expire(at: .now)
                self.scheduleCallNoticeExpiry()
            }
        }
    }

    private func receiveTick(
        _ owner: NativeLink, request: UUID, generation: UInt64, plan: inout ForegroundInboxPlan
    ) async -> Bool {
        guard receiving(owner, request, generation), let inbox else { return false }
        let now = ContinuousClock.now
        var current = ForegroundPushSnapshot(state: receptionState ?? .starting, messagesPending: false)
        // Leave user actions first in the queue. A pending hint is still held
        // by Rust if we skip this tick, not dropped or treated as a message.
        let busy = syncing || activeScopedSends != 0
        if !busy, !plan.started, plan.nextStart.map({ now >= $0 }) ?? true {
            let reply = try? await owner.call(["action": "start_push", "generation": generation,
                                               "cursor": inbox.snapshot.cursor])
            guard receiving(owner, request, generation) else { return false }
            if reply?.kind == "push_started" {
                plan.started = true
                plan.liveSince = .now
            } else {
                if reply?.error == "approval_required" || reply?.error == "account_mismatch" {
                    retire(as: .failed(issue(reply?.error)))
                    return false
                }
                if reply?.error != "busy" {
                    current = .init(state: .reconnecting, messagesPending: false)
                }
                plan.nextStart = now.advanced(by: .seconds(reply?.error == "busy" ? 1 : 12))
            }
        }
        if !busy, plan.started {
            let reply = try? await owner.call(["action": "push_snapshot", "generation": generation,
                                               "cursor": inbox.snapshot.cursor])
            guard receiving(owner, request, generation) else { return false }
            if reply?.kind == "push_snapshot", let snapshot = reply?.push {
                current = snapshot
            } else if reply?.error != "busy" {
                current = .init(state: .reconnecting, messagesPending: false)
            }
        }
        receptionState = current.state
        plan.observe(current, backlog: inbox.moreMessagesPending, at: ContinuousClock.now)
        if inbox.status != .storageLimit, plan.shouldRefresh(at: ContinuousClock.now, busy: syncing || activeScopedSends != 0) {
            // Catch-up and manual reads still update the inbox, but only a
            // live long-link message hint can request an in-app notice.
            let startedAt = !plan.quietCatchUp && current.state == .listening && current.messagesPending &&
                current.contactsPending != true ? plan.liveSince : nil
            let success = await performRefresh(foreground: generation, announcementsSince: startedAt,
                                               quietCatchUp: plan.quietCatchUp)
            guard receiving(owner, request, generation) else { return false }
            plan.completed(success, backlog: inbox.moreMessagesPending, at: ContinuousClock.now)
        }
        if plan.directoryNameRound != directoryNameRound {
            plan.directoryNameRound = directoryNameRound
            plan.directoryNames = .init()
        }
        let nameTime = ContinuousClock.now
        if plan.directoryNames.due(at: nameTime), readyForDirectoryNames(inbox, waitForAvatar: false),
           receiving(owner, request, generation) {
            let excluded = plan.directoryNames.excluded(at: nameTime)
            let peers = inbox.pendingDirectoryNames(excluding: excluded, prioritizing: displayedNamePeers,
                                                    singleOnly: plan.directoryNames.singleOnly)
            let received = peers.isEmpty ? [] : await fetchDirectoryNames(
                peers, owner: owner, inbox: inbox, request: request, generation: generation
            )
            guard receiving(owner, request, generation) else { return false }
            plan.directoryNames.completed(peers, received: received, at: .now)
        }
        if directoryInventory.due(at: .now), readyForDirectoryNames(inbox),
           receiving(owner, request, generation) {
            // One page per automatic pass keeps message sync and user
            // actions ahead of a large address book.
            await syncDirectory(owner, inbox: inbox, request: request, generation: generation, pageLimit: 1)
            guard receiving(owner, request, generation) else { return false }
        }
        if !syncing, activeScopedSends == 0, inbox.directoryStatus != .loading,
           let work = plan.contacts.work(inbox.snapshot.contactChanges ?? .init(),
                                         hasMessageCursor: !inbox.snapshot.cursor.isEmpty,
                                         at: ContinuousClock.now) {
            let success = await updateContactChanges(work, owner: owner, inbox: inbox,
                                                     request: request, generation: generation)
            guard receiving(owner, request, generation) else { return false }
            plan.contacts.completed(work, committed: success, at: ContinuousClock.now)
        } else if !plan.pending, readyForDirectoryNames(inbox), receiving(owner, request, generation) {
            let requirements = (inbox.snapshot.directory?.rosterRefreshVersions ?? [:]).filter {
                inbox.canReadLocalThread($0.key)
            }
            if let room = plan.groupRosters.take(requirements, at: .now) {
                _ = await refreshRoster(room, foreground: generation)
                return receiving(owner, request, generation)
            }
            let details = (inbox.snapshot.directory?.announcementRefreshVersions ?? [:]).filter {
                inbox.canReadLocalThread($0.key)
            }
            if let room = plan.groupDetails.take(details, at: .now) {
                await refreshGroupAnnouncement(room, owner: owner, inbox: inbox, lease: request, generation: generation)
                return receiving(owner, request, generation)
            }
            if ownNickname == nil, plan.nicknameAttempts < 3 {
                await fetchOwnNickname(owner, inbox: inbox, request: request, generation: generation, plan: &plan)
                return receiving(owner, request, generation)
            }
        }
        if receiving(owner, request, generation) { startAutomaticMediaIfAllowed() }
        return receiving(owner, request, generation)
    }

    private func fetchOwnNickname(_ owner: NativeLink, inbox: DemoStore, request: UUID,
                                  generation: UInt64, plan: inout ForegroundInboxPlan) async {
        let reply = try? await owner.call(["action": "own_account_nickname", "generation": generation])
        guard receiving(owner, request, generation), self.inbox === inbox else { return }
        // "busy" comes from FFI admission before any RPC. Do not retry a
        // missing nickname, invalid result, timeout or transport failure.
        plan.nicknameAttempts = reply?.error == "busy" ? plan.nicknameAttempts + 1 : 3
        guard let reply, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "account_profile", reply.account == account, let nickname = reply.ownNickname,
              nickname != account, nickname == nickname.trimmingCharacters(in: .whitespacesAndNewlines),
              DirectoryCache.validLabel(nickname) else { return }
        ownNickname = nickname
    }

    func prioritizeContactName(_ chat: Chat, in store: DemoStore) {
        guard phase == .connected, appInForeground, inbox === store, !chat.isFileTransfer,
              store.currentTitle(chat) == chat.id, !displayedNamePeers.contains(chat.id) else { return }
        if displayedNamePeers.count >= 64 { displayedNamePeers.removeFirst() }
        displayedNamePeers.append(chat.id)
    }

    private func readyForDirectoryNames(_ store: DemoStore, waitForAvatar: Bool = true) -> Bool {
        guard inbox === store, store.directoryStatus != .loading, !syncing, activeScopedSends == 0,
              !workingContactEdit, !updatingConversationMetadata, automaticMediaTask == nil,
              incomingCallNotice == nil, incomingConference == nil else { return false }
        #if os(iOS)
        guard voiceDisplay == nil, !waitForAvatar || !avatarInFlight else { return false }
        #endif
        return true
    }

    private func fetchDirectoryNames(
        _ peers: [String], owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64
    ) async -> Set<String> {
        let round = directoryNameRound
        updatingDirectoryNames = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingDirectoryNames = false }
        }
        guard let reply = try? await owner.call(["action":"directory_names", "generation":generation, "peers":peers]),
              receiving(owner, request, generation), self.inbox === inbox,
              round == directoryNameRound, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "directory_names", let rows = reply.directoryNames,
              inbox.rememberDirectoryNames(rows, requested: peers) else { return [] }
        // A missing or ID-only slot in a batch does not settle the name.
        // Recheck it on its own; only the exact single result can end the pass.
        return Set(rows.filter { peers.count == 1 || $0.preferredName != $0.id }.map(\.id))
    }

    private func updateContactChanges(
        _ work: ForegroundContactPlan.Work, owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64
    ) async -> Bool {
        guard receiving(owner, request, generation), self.inbox === inbox else { return false }
        let baseline = inbox.snapshot
        let checkpoint = baseline.contactChanges ?? .init()
        let input: [String: Any]
        switch work {
        case .page:
            input = ["action": "contact_changes", "generation": generation,
                     "contact_cursor": checkpoint.cursor.base64EncodedString(),
                     "message_cursor": baseline.cursor, "continuation": checkpoint.more]
        case .lookup(let peer):
            input = ["action": "contact_change_lookup", "generation": generation, "peer": peer]
        }
        updatingContactChanges = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingContactChanges = false }
        }
        guard let reply = try? await owner.call(input), receiving(owner, request, generation),
              acceptsRead(reply, owner: owner, request: request), self.inbox === inbox else { return false }
        switch work {
        case .page:
            guard reply.kind == "contact_changes", let page = reply.contactChanges else { return false }
            return inbox.applyContactChanges(page, since: baseline)
        case .lookup(let peer):
            guard reply.kind == "contact_observation", let row = reply.contactObservation else { return false }
            let committed = inbox.applyContactChangeObservation(row, peer: peer, since: baseline)
            #if os(iOS)
            if committed, inbox.isContactRemoved(peer) {
                avatarDiskCache?.invalidate(.init(peer: peer, room: nil))
                avatarCache.invalidate { $0.peer == peer }
            }
            #endif
            return committed
        }
    }

    func refresh() async {
        await yieldAutomaticMedia()
        let generation = appInForeground && receptionGeneration != 0 ? receptionGeneration : nil
        _ = await performRefresh(foreground: generation)
    }

    private func performRefresh(foreground: UInt64? = nil, announcementsSince: Date? = nil,
                                quietCatchUp: Bool = false) async -> Bool {
        guard appInForeground, phase == .connected, !syncing, activeScopedSends == 0,
              let owner = link, let inbox else { return false }
        let request = lease
        let allowed = {
            if let foreground { return self.receiving(owner, request, foreground) }
            return self.appInForeground && self.current(owner, request) &&
                self.phase == .connected && !Task.isCancelled
        }
        guard allowed() else { return false }
        lastSyncTransport = nil
        let catchingUp = quietCatchUp || inbox.moreMessagesPending
        let knownForAuto: Set<MessageKey>? = if !catchingUp, inbox.mediaDownloadPolicy.mode != .off,
                                               !inbox.snapshot.cursor.isEmpty {
            Set(inbox.snapshot.messages.map(\.key))
        } else { nil }
        let knownForNotices: Set<MessageKey>? = if !catchingUp, foreground != nil, announcementsSince != nil,
                                                  !inbox.snapshot.cursor.isEmpty,
                                                  inbox.foregroundChatAlertsEnabled || inbox.snapshot.keywordForwardRule?.enabledAt != nil {
            knownForAuto ?? Set(inbox.snapshot.messages.map(\.key))
        } else { nil }
        syncing = true
        defer {
            if current(owner, request) {
                syncing = false
                if foreground == nil { startAutomaticMediaIfAllowed() }
            }
        }
        let admitCallEvents = !catchingUp && foreground != nil && !inbox.snapshot.cursor.isEmpty
        var callEvents: [ForegroundCallEvent] = []
        var keywordMatches: [KeywordForwardCandidate] = []
        var webhookMatches: [KeywordWebhookCandidate] = []
        await inbox.refreshLive(authorized: allowed, didCommit: {
            // A catch-up burst may be followed by a recall. Do not deliver
            // historical alerts or trigger forwarding from a partial drain.
            guard !inbox.moreMessagesPending else { return }
            if admitCallEvents, allowed() { self.applyIncomingCallEvents(callEvents) }
            if allowed(), self.inbox === inbox, let started = announcementsSince, let knownForNotices {
                if let key = inbox.newestForegroundChatAlert(excluding: knownForNotices, since: started) {
                    self.showForegroundChatNotice(key)
                }
                keywordMatches = inbox.keywordForwardCandidates(excluding: knownForNotices, liveSince: started)
                webhookMatches = inbox.keywordWebhookCandidates(excluding: knownForNotices, liveSince: started,
                                                                 approvedURLs: self.keywordWebhookURLs,
                                                                 approval: self.keywordWebhookApproval)
            }
        }) { cursor in
            guard allowed() else { throw NativeIssue.unavailable }
            var input: [String: Any] = ["action": "sync", "cursor": cursor]
            if let foreground {
                input["action"] = "foreground_sync"
                input["generation"] = foreground
            }
            let reply: NativeReply
            do { reply = try await owner.call(input) }
            catch { throw InboxReceiveCode.page }
            guard allowed() else { throw NativeIssue.unavailable }
            self.lastSyncTransport = reply.syncTransport.flatMap { ["LONG", "SHORT"].contains($0) ? $0 : nil }
            if reply.error == "approval_required" || reply.error == "account_mismatch" {
                self.retire(as: .failed(self.issue(reply.error)))
                throw NativeIssue.unavailable
            }
            guard reply.kind == "page", let page = reply.page else {
                switch reply.error {
                case "transport_unavailable": throw InboxReceiveCode.transport
                case "rejected": throw InboxReceiveCode.service
                case "busy", "cancelled": throw InboxReceiveCode.busy
                default: throw InboxReceiveCode.page
                }
            }
            if admitCallEvents, let arrivals = page.callEvents, arrivals.count <= 16 {
                callEvents.append(contentsOf: arrivals)
            }
            return page
        }
        guard allowed() else { return false }
        switch inbox.status {
        case .continuing:
            trimAutomaticMedia(inbox)
            return true
        case .caughtUp, .updated:
            if let foreground, !keywordMatches.isEmpty {
                await forwardKeywordMatches(keywordMatches, in: inbox, owner: owner,
                                            lease: request, foreground: foreground)
                guard allowed(), self.inbox === inbox else { return false }
            }
            if let foreground, !webhookMatches.isEmpty {
                await forwardKeywordWebhooks(webhookMatches, in: inbox, owner: owner, lease: request, foreground: foreground)
                guard allowed(), self.inbox === inbox else { return false }
            }
            trimAutomaticMedia(inbox)
            if let knownForAuto {
                enqueueAutomaticMedia(inbox.snapshot.messages.filter { !knownForAuto.contains($0.key) }, inbox: inbox)
            }
            return true
        default: return false
        }
    }

    private func forwardKeywordMatches(_ matches: [KeywordForwardCandidate], in store: DemoStore,
                                       owner: NativeLink, lease request: UUID, foreground generation: UInt64) async {
        func canForward() -> Bool {
            guard receiving(owner, request, generation), inbox === store, activeScopedSends == 0,
                  !workingContactEdit, incomingCallNotice == nil, incomingConference == nil else { return false }
            #if os(iOS)
            guard voiceDisplay == nil else { return false }
            #endif
            return true
        }
        for item in matches {
            guard canForward() else { return }
            let driver = KeywordForwardDriver(account: account) { intent in
                await self.submitText(intent, authorized: { canForward() && store.ownsKeywordForward(intent, for: item) })
            }
            // Do not keep sending a batch if a prior result is ambiguous.
            guard await store.submitKeywordForward(item, using: driver) == .accepted else { return }
        }
    }

    private func permitsKeywordWebhook(store: DemoStore, owner: NativeLink, lease request: UUID,
                                       foreground generation: UInt64) -> Bool {
        guard generation != 0, receiving(owner, request, generation), inbox === store, store.hasOpenLiveInbox,
              !workingContactEdit, activeScopedSends == 0, incomingCallNotice == nil, incomingConference == nil
        else { return false }
        #if os(iOS)
        guard voiceDisplay == nil, UIApplication.shared.isProtectedDataAvailable else { return false }
        #endif
        return true
    }

    private func forwardKeywordWebhooks(_ matches: [KeywordWebhookCandidate], in store: DemoStore,
                                         owner: NativeLink, lease request: UUID, foreground generation: UInt64) async {
        let permitted = { self.permitsKeywordWebhook(store: store, owner: owner, lease: request, foreground: generation) }
        for item in matches {
            guard permitted() else { return }
            let phase = await store.submitKeywordWebhook(item, approvedURLs: keywordWebhookURLs,
                                                         approval: keywordWebhookApproval, permitted: permitted) {
                claim, message, canSend in
                guard canSend() else { return .notSubmitted }
                return await self.postKeywordWebhook(url: claim.url, event: claim.id, message: message,
                                                      owner: owner, foreground: generation)
            }
            if phase != .accepted { return }
        }
    }

    func testKeywordWebhook(_ url: String, in store: DemoStore) async -> KeywordWebhookPhase {
        guard let owner = link, !syncing, keywordWebhookURLs.contains(url),
              permitsKeywordWebhook(store: store, owner: owner, lease: lease, foreground: receptionGeneration)
        else { return .notSubmitted }
        let instant = ContinuousClock().now
        guard lastKeywordWebhookProbe.map({ $0.duration(to: instant) >= .seconds(10) }) ?? true else { return .notSubmitted }
        lastKeywordWebhookProbe = instant
        return await postKeywordWebhook(url: url, event: UUID(), message: nil, owner: owner, foreground: receptionGeneration)
    }

    private func postKeywordWebhook(url: String, event: UUID, message: KeywordWebhookMessage?,
                                    owner: NativeLink, foreground generation: UInt64) async -> KeywordWebhookPhase {
        var command: [String: Any] = ["action": "keyword_webhook", "generation": generation, "account": account,
                                      "url": url, "event": event.uuidString.lowercased()]
        if let message {
            var fields: [String: Any] = ["thread": message.key.threadID, "server_id": message.key.serverOrLocalID,
                                         "matched": message.matched, "excerpt": message.excerpt, "created_at": message.createdAt]
            if let sender = message.sender { fields["sender"] = sender }
            command["message"] = fields
        }
        do {
            let reply = try await owner.call(command)
            switch reply.kind {
            case "webhook_accepted": return .accepted
            case "webhook_rejected": return .rejected
            case "webhook_not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    private func acceptsRead(_ reply: NativeReply, owner: NativeLink, request: UUID) -> Bool {
        guard current(owner, request), phase == .connected, !Task.isCancelled else { return false }
        if reply.error == "approval_required" || reply.error == "account_mismatch" {
            retire(as: .failed(issue(reply.error)))
            return false
        }
        return true
    }

    func canManageLocalStorage(in store: DemoStore) -> Bool {
        phase == .connected && appInForeground && link != nil && inbox === store && store.hasOpenLiveInbox
    }

    func localInboxBytes(in store: DemoStore) -> Int64? {
        guard canManageLocalStorage(in: store) else { return nil }
        return try? DiskInbox.appSupport(for: account).storedByteCount()
    }

    var automaticMediaCachedCount: Int { automaticMediaCache.entries.count }

    @discardableResult
    func clearAutomaticMedia(in store: DemoStore) -> Bool {
        guard canManageLocalStorage(in: store) else { return false }
        // This drops only temporary copies and fences late transfer results;
        // the user's policy and remaining connection budget stay as they are.
        resetAutomaticMedia()
        return true
    }

    func localStickerPackUsage(in store: DemoStore) -> StickerPackCache.Usage? {
        guard canManageLocalStorage(in: store) else { return nil }
        return try? StickerPackCache.appCache(account: account).usage(keeping: pendingStickerArchives())
    }

    enum PackCacheClearResult { case cleared(Int), busy, incomplete, unavailable }

    func clearDownloadedStickerPacks(in store: DemoStore) -> PackCacheClearResult {
        guard canManageLocalStorage(in: store) else { return .unavailable }
        guard !libraryMutationRunning else { return .busy }
        do {
            return .cleared(try StickerPackCache.appCache(account: account)
                .clearDownloadedPacks(keeping: pendingStickerArchives()))
        } catch {
            return .incomplete
        }
    }

    private func pendingStickerArchives() throws -> [String] {
        try stickerJournal().records.compactMap {
            if case .archive(let pack) = $0.edit { return pack }
            return nil
        }
    }

    var mediaPolicy: MediaDownloadPolicy { inbox?.mediaDownloadPolicy ?? .init() }

    @discardableResult
    func changeMediaPolicy(_ policy: MediaDownloadPolicy) -> Bool {
        guard phase == .connected, let inbox, inbox.saveMediaDownloadPolicy(policy) else { return false }
        resetAutomaticMedia()
        setupMediaMonitor()
        return true
    }

    func cancelAutomaticMedia() {
        automaticMediaQueue.removeAll()
        automaticMediaWaiting = 0
        automaticMediaTask?.cancel()
    }

    private func setupMediaMonitor() {
        guard appInForeground, phase == .connected, mediaPolicy.mode != .off else {
            stopMediaMonitor()
            return
        }
        guard mediaMonitor == nil else { return }
        let token = UUID()
        mediaMonitorToken = token
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let state = MediaDownloadNetwork(available: path.status == .satisfied,
                wifi: path.usesInterfaceType(.wifi), cellular: path.usesInterfaceType(.cellular),
                expensive: path.isExpensive, constrained: path.isConstrained)
            Task { @MainActor [weak self] in
                guard let self, self.mediaMonitorToken == token else { return }
                self.mediaNetwork = state
                if !self.mediaPolicy.allows(state, foreground: self.appInForeground) {
                    self.automaticMediaTask?.cancel()
                } else {
                    self.startAutomaticMediaIfAllowed()
                }
            }
        }
        mediaMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "xiaomei.media-network"))
    }

    private func stopMediaMonitor() {
        mediaMonitorToken = UUID()
        mediaMonitor?.cancel()
        mediaMonitor = nil
        mediaNetwork = .init()
    }

    private func resetAutomaticMedia() {
        cancelAutomaticMedia()
        automaticMediaToken = UUID()
        automaticMediaCache = .init()
        automaticMediaCachedBytes = 0
        automaticMediaActivity = .init()
    }

    private func yieldAutomaticMedia() async {
        nextAutomaticMediaAfter = ContinuousClock.now.advanced(by: .seconds(2))
        guard let work = automaticMediaTask else { return }
        work.cancel()
        await work.value
        nextAutomaticMediaAfter = ContinuousClock.now.advanced(by: .seconds(2))
    }

    private func stillOffers(_ item: AutomaticMediaItem, inbox: DemoStore) -> Bool {
        switch item.offer {
        case .file(let file): inbox.file(for: item.key) == file
        case .original(let picture, _), .preview(let picture, _, _): inbox.picture(for: item.key) == picture
        case .movie(let movie, _): inbox.video(for: item.key) == movie
        case .voice(let voice, _): inbox.voice(for: item.key) == voice
        case .sticker(let sticker, _): inbox.sticker(for: item.key) == sticker
        }
    }

    private struct TrackedDownload {
        let token: LocalDownloadJournal.Token
        let lease: UUID
        let tracker: Task<Void, Never>?
    }

    private func trackDownload(_ subject: LocalDownloadTask.Subject, staging: AttachmentStaging? = nil)
        -> TrackedDownload? {
        guard phase == .connected, appInForeground,
              let token = manualDownloadJournal.begin(subject, size: staging?.boundary) else { return nil }
        let request = lease
        let tracker: Task<Void, Never>?
        if let staging, case .exact(let total) = staging.boundary {
            tracker = Task { [weak self] in
                var last: UInt64 = 0
                while !Task.isCancelled, let self, self.lease == request, self.phase == .connected {
                    let bytes = staging.currentBytes
                    if bytes > last {
                        self.manualDownloadJournal.progress(token, bytes: bytes)
                        last = bytes
                    }
                    if bytes >= total { return }
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
            }
        } else { tracker = nil }
        return .init(token: token, lease: request, tracker: tracker)
    }

    private func finishDownload(_ work: TrackedDownload?, completed: Bool) {
        guard let work else { return }
        work.tracker?.cancel()
        guard work.lease == lease, phase == .connected else { return }
        manualDownloadJournal.finish(work.token, outcome: completed ? .verified : Task.isCancelled ? .cancelled : .unavailable)
    }

    func localDownloadTasks(for store: DemoStore) -> [LocalDownloadTask] {
        guard phase == .connected, appInForeground, inbox === store else { return [] }
        let threads = Set(store.localArchiveThreads().map(\.id))
        var projected = manualDownloadJournal.activeRows
        if let record = automaticMediaActivity.active {
            projected.append(.init(id: .media(record.id), phase: .automatic(record.phase), date: nil))
        }
        for entry in automaticMediaCache.entries.reversed() where stillOffers(entry.item, inbox: store) &&
            entry.copy.matches(entry.item.offer) {
            projected.append(.init(id: .media(entry.item.slot), phase: .cached, date: nil))
        }
        if automaticMediaWaiting > 0 {
            projected += automaticMediaQueue.filter { stillOffers($0, inbox: store) }.map {
                .init(id: .media($0.slot), phase: .queued, date: nil)
            }
        }
        projected += manualDownloadJournal.recentRows
        projected += automaticMediaActivity.issues.map { .init(id: .media($0.id), phase: .automatic($0.phase), date: nil) }
        var seen = Set<LocalDownloadTask.Subject>()
        return projected.filter { row in
            if let key = row.id.key {
                guard threads.contains(key.threadID), !store.isRecalled(key) else { return false }
                if row.id.quoted {
                    guard let variant = row.id.mcpVariant,
                          store.quotedMedia(for: key)?.mediaVariants.contains(variant) == true else { return false }
                }
            }
            return seen.insert(row.id).inserted
        }
    }

    func localMediaObservation(_ row: ChatMessage, inbox: DemoStore) -> LocalMediaStatus.Observation {
        guard self.inbox === inbox, phase == .connected, appInForeground,
              inbox.isLocalReadRecord(row) else { return .init() }
        var observation = LocalMediaStatus.Observation()
        let key = row.key
        observation.originalAvailable = row.attachedImage != nil && originalPictureOffer(key) != nil
        #if os(iOS)
        if row.attachedLink?.kind == .channels, channelsCoverRequest(key, in: inbox) != nil {
            observation.channelsCoverAvailable = true
            if channelsCoverCache.get(key, at: .now)?.value?.cgImage != nil {
                observation.ready.insert(.channelsCover)
            }
        }
        #endif
        for entry in automaticMediaCache.entries where entry.item.key == key &&
            stillOffers(entry.item, inbox: inbox) && entry.copy.matches(entry.item.offer) {
            observation.ready.insert(.init(entry.item.slot.kind))
        }
        if automaticMediaWaiting > 0 {
            for item in automaticMediaQueue where item.key == key && stillOffers(item, inbox: inbox) {
                observation.queued.insert(.init(item.slot.kind))
            }
        }
        for entry in automaticMediaActivity.rows(for: key, matching: { stillOffers($0, inbox: inbox) }) {
            let variant = LocalMediaStatus.Variant(entry.id.kind)
            if observation.activity[variant] == nil { observation.activity[variant] = entry.phase }
        }
        return observation
    }

    #if os(iOS)
    func reviewDownloadRetry(_ row: LocalDownloadTask, store: DemoStore) -> LocalDownloadRetry? {
        guard row.phase.retryable, let scope = shortcutDraftScope(store: store),
              localDownloadTasks(for: store).contains(row) else { return nil }
        let originalOffered = row.id.mcpVariant == .originalImage &&
            row.id.key.flatMap { originalPictureOffer($0, quoted: row.id.quoted) } != nil
        return .init(task: row, lease: scope, store: store, originalOffered: originalOffered)
    }

    func permitsDownloadRetry(_ review: LocalDownloadRetry, store: DemoStore) -> Bool {
        UIApplication.shared.isProtectedDataAvailable && shortcutDraftScope(store: store) == review.lease &&
            review.sourceStillMatches(in: store)
    }

    func retryDownload(_ review: LocalDownloadRetry, store: DemoStore, permitted: @escaping () -> Bool) async throws
        -> LocalDownloadRetryResult {
        func current() -> Bool { !Task.isCancelled && permitted() && permitsDownloadRetry(review, store: store) }
        guard current(), summaryDeliveryScope(store: store) == review.lease,
              localDownloadTasks(for: store).first(where: { $0.id == review.subject })?.phase.retryable == true
        else { throw NativeIssue.unavailable }
        if case .stickerPack(let pack) = review.subject {
            let (status, bundle) = await downloadStickerPack(pack)
            guard current() else { throw NativeIssue.unavailable }
            return .pack(status, bundle?.entries.count)
        }
        guard let row = review.message, let variant = review.subject.mcpVariant else { throw NativeIssue.unavailable }
        let key = row.key
        let isQuoted = review.subject.quoted
        let result: LocalDownloadRetryResult
        switch variant {
        case .file:
            guard let file = row.attachedFile else { throw NativeIssue.unavailable }
            let staging: AttachmentStaging
            if let ready = cachedFile(key) { staging = ready }
            else {
                staging = try AttachmentStaging(file: file)
                try await downloadFile(key, into: staging, permits: current)
            }
            result = .file(.init(staging: staging, url: staging.url, bytes: staging.expectedBytes))
        case .originalImage:
            let image: StagedOriginalPicture
            if !isQuoted, let ready = cachedOriginal(key) { image = ready }
            else {
                guard let offer = originalPictureOffer(key, quoted: isQuoted) else { throw NativeIssue.unavailable }
                image = try await downloadOriginalPicture(key, into: StagedOriginalPicture.prepare(offer),
                                                            quoted: isQuoted, permits: current)
            }
            result = .file(.init(staging: image.staging, url: image.url, bytes: image.byteCount))
        case .standardImage, .thumbnail, .originalPreview:
            guard case .preview(let requested) = variant.cacheSlot else { throw NativeIssue.unavailable }
            result = .preview(try await previewPicture(key, using: requested, quoted: isQuoted, permits: current))
        case .standardVideo, .originalVideo:
            guard case .movie(let kind) = variant.cacheSlot,
                  let offer = row.attachedVideo?.copies.first(where: { $0.kind == kind }) else { throw NativeIssue.unavailable }
            let movie: StagedVideo
            if let ready = cachedVideo(key, kind: kind) { movie = ready }
            else {
                let staging = try offer.makeStaging()
                let format = try await downloadVideo(key, copy: kind, into: staging, permits: current)
                movie = try StagedVideo(staging: staging, kind: kind, format: format)
            }
            result = .file(.init(staging: movie.staging, url: movie.url, bytes: offer.byteCount))
        case .voice, .voiceEncoded:
            let encoded = variant == .voiceEncoded
            let data = try await downloadVoice(key, encoded: encoded, permits: current)
            result = .file(try await .stage(data, name: encoded ? "语音.silk" : "语音.wav",
                                      maximum: encoded ? VoiceWave.maxEncodedBytes : VoiceWave.maxBytes))
        case .sticker:
            let data = try await downloadSticker(key, quoted: isQuoted, permits: current)
            let ext: String
            if data.starts(with: [0xff, 0xd8, 0xff]) { ext = "jpg" }
            else if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { ext = "png" }
            else if data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) { ext = "gif" }
            else { throw NativeIssue.invalidReply }
            result = .file(try await .stage(data, name: "表情." + ext, maximum: StickerFrames.receiveLimit))
        case .channels:
            let clip = try await downloadChannels(key, permits: current)
            result = .file(.init(staging: clip.staging, url: clip.url, bytes: clip.byteCount))
        case .channelsCover: throw NativeIssue.unavailable // Not an admitted task subject.
        }
        guard current() else { throw NativeIssue.unavailable }
        return result
    }

    func mcpCachedMedia(_ row: ChatMessage, variant: LocalMediaStatus.Variant,
                        in store: DemoStore) -> LocalMCPMediaCopy.Lookup {
        guard inbox === store, phase == .connected, appInForeground, !Task.isCancelled,
              store.localReadMessage(row.key, thread: row.threadID) == row else { return .missing }
        if variant == .channelsCover {
            guard channelsCoverRequest(row.key, in: store) != nil,
                  let cover = channelsCoverCache.get(row.key, at: .now)?.value?.cgImage else { return .missing }
            return LocalMCPMediaCopy.read(.preview(.init(images: [cover], ends: [], cycles: nil, limited: false)))
        }
        guard let kind = variant.cacheSlot, let entry = cachedMedia(row.key, kind: kind),
              entry.copy.matches(entry.item.offer) else { return .missing }
        return LocalMCPMediaCopy.read(entry.copy)
    }

    func downloadForMCP(_ selection: LocalMCPAttachmentSelection, store: DemoStore, scope: UUID,
                        permitted: @escaping () -> Bool) async throws -> LocalMCPDownloadAsset {
        let key = selection.key
        let cap = LocalMCPDownloadAsset.maximumBytes
        func current() -> Bool {
            guard !Task.isCancelled, permitted(), shortcutDraftScope(store: store) == scope,
                  let row = store.localReadMessage(key, thread: key.threadID) else { return false }
            return selection.isCurrent(row, in: store)
        }
        func read(_ staging: AttachmentStaging, at url: URL, count: UInt64, name: String, mime: String) async throws
            -> LocalMCPDownloadAsset {
            guard current(), (1...UInt64(cap)).contains(count) else { throw FileChoiceError.tooLarge }
            let worker = Task.detached(priority: .userInitiated) {
                let bytes = try staging.readBoundedCopy(at: url, confirmedBytes: count, maximum: cap)
                return try LocalMCPDownloadAsset(bytes: bytes, name: name, mime: mime)
            }
            return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        }
        guard current(), summaryDeliveryScope(store: store) == scope, let row = store.localReadMessage(key, thread: key.threadID)
        else { throw NativeIssue.unavailable }
        let asset: LocalMCPDownloadAsset
        switch selection.variant {
        case .file:
            guard let file = row.attachedFile, let count = selection.byteCount, count <= UInt64(cap)
            else { throw FileChoiceError.tooLarge }
            let staging: AttachmentStaging
            if let ready = cachedFile(key) { staging = ready }
            else {
                staging = try AttachmentStaging(file: file, readable: true)
                try await downloadFile(key, into: staging, permits: current)
            }
            asset = try await read(staging, at: staging.url, count: count, name: file.name, mime: "application/octet-stream")
        case .originalImage:
            guard let offer = originalPictureOffer(key, quoted: selection.isQuoted),
                  offer.expectedBytes.map({ $0 <= UInt64(cap) }) ?? true else { throw FileChoiceError.tooLarge }
            let picture: StagedOriginalPicture
            if !selection.isQuoted, let cached = cachedOriginal(key) { picture = cached }
            else {
                picture = try await downloadOriginalPicture(key, into: StagedOriginalPicture.prepare(offer),
                                                            quoted: selection.isQuoted, permits: current)
            }
            let mime: String
            switch picture.format {
            case .jpg: mime = "image/jpeg"
            case .png: mime = "image/png"
            case .gif: mime = "image/gif"
            case .webp: mime = "image/webp"
            case .wxgf: mime = "image/x-wxgf"
            }
            asset = try await read(picture.staging, at: picture.url, count: picture.byteCount,
                                   name: "原图." + picture.format.rawValue, mime: mime)
        case .standardImage, .thumbnail, .originalPreview:
            guard case .preview(let variant) = selection.variant.cacheSlot else { throw NativeIssue.unavailable }
            let preview = try await previewPicture(key, using: variant, quoted: selection.isQuoted, permits: current)
            let worker = Task.detached(priority: .userInitiated) {
                guard case .ready(let copy) = LocalMCPMediaCopy.read(.preview(preview)) else { throw NativeIssue.unavailable }
                return try LocalMCPDownloadAsset(bytes: copy.bytes, name: "图片预览.jpg", mime: copy.mime)
            }
            asset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        case .standardVideo, .originalVideo:
            guard case .movie(let kind) = selection.variant.cacheSlot, let count = selection.byteCount,
                  count <= UInt64(cap), let offered = row.attachedVideo?.copies.first(where: { $0.kind == kind })
            else { throw FileChoiceError.tooLarge }
            let video: StagedVideo
            if let cached = cachedVideo(key, kind: kind) { video = cached }
            else {
                let staging = try offered.makeStaging()
                let format = try await downloadVideo(key, copy: kind, into: staging, permits: current)
                video = try StagedVideo(staging: staging, kind: kind, format: format)
            }
            let mime = video.url.pathExtension == "mov" ? "video/quicktime" : "video/mp4"
            asset = try await read(video.staging, at: video.url, count: count, name: video.url.lastPathComponent, mime: mime)
        case .voice, .voiceEncoded:
            let encoded = selection.variant == .voiceEncoded
            let bytes = try await downloadVoice(key, encoded: encoded, permits: current)
            let worker = Task.detached(priority: .userInitiated) {
                try LocalMCPDownloadAsset(bytes: bytes, name: encoded ? "语音.silk" : "语音.wav",
                                          mime: encoded ? "audio/silk" : "audio/wav")
            }
            asset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        case .sticker:
            let data = try await downloadSticker(key, quoted: selection.isQuoted, permits: current)
            let sticker = selection.isQuoted ? store.quotedMedia(for: key)?.sticker : row.attachedSticker
            guard let digest = sticker?.digest else { throw NativeIssue.unavailable }
            let worker = Task.detached(priority: .userInitiated) {
                guard AttachedSticker.identity(data) == digest else { throw NativeIssue.invalidReply }
                let format: (String, String)
                if data.starts(with: [0xff, 0xd8, 0xff]) { format = ("jpg", "image/jpeg") }
                else if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { format = ("png", "image/png") }
                else if data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) {
                    format = ("gif", "image/gif")
                } else { throw NativeIssue.invalidReply }
                return try LocalMCPDownloadAsset(bytes: data, name: "表情." + format.0, mime: format.1)
            }
            asset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        case .channels:
            await yieldAutomaticMedia()
            let clip = try await downloadChannels(key, permits: current)
            asset = try await read(clip.staging, at: clip.url, count: clip.byteCount, name: "视频号视频.mp4", mime: "video/mp4")
        case .channelsCover:
            guard let demand = channelsCoverRequest(key, in: store) else { throw NativeIssue.unavailable }
            await yieldAutomaticMedia()
            guard let cover = await loadChannelsCover(demand, store: store, permits: current)?.cgImage else {
                throw NativeIssue.unavailable
            }
            let worker = Task.detached(priority: .userInitiated) {
                let still = PicturePresentation(images: [cover], ends: [], cycles: nil, limited: false)
                guard case .ready(let copy) = LocalMCPMediaCopy.read(.preview(still)) else { throw NativeIssue.unavailable }
                return try LocalMCPDownloadAsset(bytes: copy.bytes, name: "视频号封面.jpg", mime: copy.mime)
            }
            asset = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        }
        guard current() else { throw NativeIssue.unavailable }
        return asset
    }
    #endif

    private func trimAutomaticMedia(_ inbox: DemoStore) {
        let policy = inbox.mediaDownloadPolicy
        automaticMediaQueue = automaticMediaQueue.filter { stillOffers($0, inbox: inbox) && policy.admits($0.offer.bytes) }
        var activity = automaticMediaActivity
        let sourceLost = activity.retain { stillOffers($0, inbox: inbox) }
        if sourceLost || activity.issues.count != automaticMediaActivity.issues.count {
            automaticMediaActivity = activity
        }
        if sourceLost { automaticMediaTask?.cancel() }
        var media = automaticMediaCache
        media.retain { stillOffers($0, inbox: inbox) }
        if media.entries.count != automaticMediaCache.entries.count { automaticMediaCache = media }
        automaticMediaWaiting = automaticMediaQueue.count
        automaticMediaCachedBytes = automaticMediaCache.bytes
    }

    private func enqueueAutomaticMedia(_ rows: [ChatMessage], inbox: DemoStore) {
        let policy = inbox.mediaDownloadPolicy
        guard appInForeground, policy.mode != .off else { return }
        var queued = Set(automaticMediaQueue.map(\.slot))
        for row in rows.reversed() where automaticMediaQueue.count < MediaDownloadPolicy.maxQueued {
            let candidates = AutomaticMediaItem.plans(row, policy: policy, originalBytes: {
                originalPictureOffer(row.key)?.expectedBytes
            }, reservation: { kind, packet in
                prefetchReservation(kind, key: row.key, packet: packet)
            })
            for item in candidates where automaticMediaQueue.count < MediaDownloadPolicy.maxQueued {
                if queued.insert(item.slot).inserted, stillOffers(item, inbox: inbox) {
                    automaticMediaQueue.append(item)
                }
            }
        }
        automaticMediaWaiting = automaticMediaQueue.count
    }

    private func prefetchReservation(_ kind: String, key: MessageKey, packet: Data) -> UInt64? {
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "account": account, "kind": kind, "media": pictureLookup(key, packet: packet)
        ]) else { return nil }
        let reserved = data.withUnsafeBytes { buffer in
            let raw = buffer.bindMemory(to: UInt8.self)
            return xm_media_prefetch_reservation(raw.baseAddress, raw.count)
        }
        return reserved > 0 ? reserved : nil
    }

    private func startAutomaticMediaIfAllowed() {
        guard phase == .connected, let inbox, !syncing, !updatingContactChanges,
              activeScopedSends == 0, automaticMediaTask == nil,
              nextAutomaticMediaAfter.map({ .now >= $0 }) ?? true,
              mediaPolicy.allows(mediaNetwork, foreground: appInForeground) else { return }
        trimAutomaticMedia(inbox)
        while let next = automaticMediaQueue.first, next.offer.bytes > mediaSessionBudget {
            automaticMediaActivity.skipForConnectionLimit(next)
            automaticMediaQueue.removeFirst()
        }
        guard !automaticMediaQueue.isEmpty else { automaticMediaWaiting = 0; return }
        let item = automaticMediaQueue.removeFirst()
        automaticMediaWaiting = automaticMediaQueue.count
        mediaSessionBudget -= item.offer.bytes
        automaticMediaActivity.begin(item)
        let token = automaticMediaToken
        let owner = lease
        automaticMediaTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.automaticMediaTask = nil
                if self.automaticMediaToken == token { self.automaticMediaActivity.finish(item, failed: false) }
            }
            do {
                guard !Task.isCancelled, self.automaticMediaToken == token, self.lease == owner,
                      self.mediaPolicy.allows(self.mediaNetwork, foreground: self.appInForeground),
                      self.stillOffers(item, inbox: inbox) else { return }
                let copy = try await self.prefetch(item, token: token)
                guard self.automaticMediaToken == token, self.lease == owner, self.inbox === inbox,
                      !Task.isCancelled, self.mediaPolicy.allows(self.mediaNetwork, foreground: self.appInForeground),
                      self.stillOffers(item, inbox: inbox) else { return }
                self.automaticMediaCache.insert(item, copy: copy)
                self.automaticMediaCachedBytes = self.automaticMediaCache.bytes
            } catch {
                if !Task.isCancelled, self.automaticMediaToken == token, self.lease == owner,
                   self.inbox === inbox, self.stillOffers(item, inbox: inbox) {
                    self.automaticMediaActivity.finish(item, failed: true)
                }
            }
        }
    }

    private func observePrefetch<T>(_ item: AutomaticMediaItem, token: UUID, staging: AttachmentStaging,
                                     operation: () async throws -> T) async rethrows -> T {
        let observer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, self.automaticMediaToken == token,
                      let active = self.automaticMediaActivity.active, active.id == item.slot,
                      case .receiving(let previous, _) = active.phase else { return }
                let bytes = staging.currentBytes
                if bytes > previous { self.automaticMediaActivity.report(bytes, for: item) }
            }
        }
        defer { observer.cancel() }
        return try await operation()
    }

    private func prefetch(_ item: AutomaticMediaItem, token: UUID) async throws -> AutomaticMediaCopy {
        switch item.offer {
        case .file(let file):
            let target = try AttachmentStaging(file: file)
            return try await observePrefetch(item, token: token, staging: target) {
                try await downloadFile(item.key, into: target, automatic: true)
                return .file(target)
            }
        case .original(_, let bytes):
            let target = try StagedOriginalPicture.prepare(.known(bytes))
            return try await observePrefetch(item, token: token, staging: target) {
                .original(try await downloadOriginalPicture(item.key, into: target, automatic: true))
            }
        case .movie(_, let copy):
            let target = try copy.makeStaging()
            return try await observePrefetch(item, token: token, staging: target) {
                let format = try await downloadVideo(item.key, copy: copy.kind, into: target, automatic: true)
                return .movie(try StagedVideo(staging: target, kind: copy.kind, format: format))
            }
        case .preview(_, let variant, let budget):
            return .preview(try await previewPicture(item.key, using: variant, reservation: budget))
        case .voice(_, let budget):
            return .voice(try await downloadVoice(item.key, reservation: budget))
        case .sticker(_, let budget):
            return .sticker(try await downloadSticker(item.key, reservation: budget))
        }
    }

    private func clearAutomaticIssue(_ key: MessageKey, kind: AutomaticMediaItem.Slot.Kind) {
        let slot = AutomaticMediaItem.Slot(key: key, kind: kind)
        if automaticMediaActivity.issues.contains(where: { $0.id == slot }) {
            automaticMediaActivity.clearIssue(slot)
        }
    }

    func cachedFile(_ key: MessageKey) -> AttachmentStaging? {
        guard let entry = cachedMedia(key, kind: .file), case .file(let copy) = entry.copy else { return nil }
        return copy
    }

    func cachedOriginal(_ key: MessageKey) -> StagedOriginalPicture? {
        guard let entry = cachedMedia(key, kind: .original), case .original(let copy) = entry.copy else { return nil }
        return copy
    }

    func cachedVideo(_ key: MessageKey, kind: VideoKind) -> StagedVideo? {
        guard let entry = cachedMedia(key, kind: .movie(kind)),
              case .movie(let copy) = entry.copy else { return nil }
        return copy
    }

    #if os(iOS)
    func cachedConversationMediaImage(_ key: MessageKey, in store: DemoStore) -> CGImage? {
        guard inbox === store, store.canReadLocalThread(key.threadID) else { return nil }
        for variant: PictureVariant in [.thumbnail, .standard] {
            if let entry = cachedMedia(key, kind: .preview(variant)),
               case .preview(let presentation) = entry.copy, let image = presentation.images.first { return image }
        }
        return nil
    }
    #endif

    private func cachedMedia(_ key: MessageKey, kind: AutomaticMediaItem.Slot.Kind) -> AutomaticMediaCache.Entry? {
        guard phase == .connected, appInForeground, let inbox else { return nil }
        let slot = AutomaticMediaItem.Slot(key: key, kind: kind)
        return automaticMediaCache.entries.first { $0.item.slot == slot &&
            stillOffers($0.item, inbox: inbox) && $0.copy.ready }
    }

    private func friendRequestJournal() throws -> FriendRequestJournal {
        if let friendJournal { return friendJournal }
        let path = try DiskInbox.appSupport(for: account).url.deletingPathExtension()
            .appendingPathExtension("friend-requests.json")
        let journal = try FriendRequestJournal(account: account, disk: DiskInbox(url: path))
        friendJournal = journal
        return journal
    }

    func friendRequestHistory() throws -> [FriendRequestJournal.Record] {
        guard phase == .connected else { throw FriendIssue.unavailable }
        return try friendRequestJournal().records
    }

    func forgetFriendDiscovery() {
        friendDiscovery = nil
        friendDiscoveryEpoch = UUID()
    }

    func discoverFriend(_ wxID: String) async throws -> FriendDiscovery {
        try await discoverFriend(wxID, permitted: { true })
    }

    func discoverFriend(_ wxID: String, permitted: () -> Bool) async throws -> FriendDiscovery {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit,
              FriendDiscovery.validQuery(wxID), permitted()
        else { throw FriendIssue.unavailable }
        forgetFriendDiscovery()
        let generation = friendDiscoveryEpoch
        let request = lease
        let start = ContinuousClock.now
        discoveringFriend = true
        activeScopedSends += 1
        defer { discoveringFriend = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"discover_friend", "query":wxID])
        guard acceptsRead(reply, owner: owner, request: request), generation == friendDiscoveryEpoch, permitted()
        else { throw FriendIssue.unavailable }
        if reply.error == "rejected" { throw FriendIssue.noUsableMatch }
        guard reply.kind == "discovery", let result = reply.discovery, result.query == wxID, result.isValid
        else { throw FriendIssue.unavailable }
        if result.reference != nil {
            friendDiscovery = (result, start.advanced(by: .seconds(Int64(result.validForSeconds))))
        }
        return result
    }

    func submitFriend(_ selected: FriendDiscovery, greeting: String, privacy: FriendPrivacy) async -> FriendRequestOutcome {
        await submitFriend(selected, greeting: greeting, privacy: privacy, reviewed: nil, permitted: { true })
    }

    func reviewedFriendSendReceipt(operation: String, in store: DemoStore) throws -> FriendRequestJournal.Record? {
        guard phase == .connected, self.inbox === store, store.hasOpenLiveInbox, appInForeground,
              !Task.isCancelled else { throw FriendIssue.unavailable }
        return try friendRequestJournal().reviewedRecord(operation: operation)
    }

    func submitFriend(_ selected: FriendDiscovery, greeting: String, privacy: FriendPrivacy,
                      reviewed: ReviewedFriendSend?, permitted: () -> Bool) async -> FriendRequestOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link, !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit,
              selected.isValid, let ref = selected.reference, let proof = friendDiscovery,
              proof.match == selected, ContinuousClock.now < proof.until,
              FriendDiscovery.validGreeting(greeting), permitted(),
              let journal = try? friendRequestJournal()
        else { return .notSubmitted }
        if let reviewed {
            guard ReviewedFriendSend(operation: reviewed.operation, peer: selected.peer, greeting: greeting) == reviewed
            else { return .notSubmitted }
            if let receipt = journal.reviewedRecord(operation: reviewed.operation) {
                guard receipt.peer == selected.peer, receipt.reviewFingerprint == reviewed.fingerprint else { return .notSubmitted }
                return receipt.outcome == .submitting ? .needsReview : receipt.outcome
            }
        }
        guard let record = try? journal.begin(peer: selected.peer, reviewed: reviewed) else { return .notSubmitted }
        let request = lease
        forgetFriendDiscovery()
        submittingFriend = true
        activeScopedSends += 1
        defer { submittingFriend = false; activeScopedSends -= 1 }
        var intent: [String: Any] = [
            "operation":record.operation, "account":account, "peer":selected.peer,
            "reference":ref, "greeting":greeting
        ]
        if let fields = privacy.wire { intent["privacy"] = fields }
        let outcome: FriendRequestOutcome
        do {
            let reply = try await owner.call(["action":"send_friend_request", "intent":intent])
            switch reply.kind {
            case "friend_request_accepted": outcome = .accepted
            case "rejected": outcome = .rejected
            case "not_submitted": outcome = .notSubmitted
            default: outcome = .needsReview
            }
            if current(owner, request), reply.error == "approval_required" {
                retire(as: .failed(issue(reply.error)))
            }
        } catch { outcome = .needsReview }
        do { try journal.finish(record, outcome: outcome); return outcome }
        catch { return .needsReview }
    }

    func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                privacy: FriendPrivacy) async -> FriendRequestOutcome {
        await submitFriendAcceptance(record, request: request, privacy: privacy, permitted: { true })
    }

    #if os(iOS)
    func submitReviewedFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                        privacy: FriendPrivacy, scope: UUID, store: DemoStore,
                                        permits: () -> Bool) async -> FriendRequestOutcome {
        await submitFriendAcceptance(record, request: request, privacy: privacy, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permits()
        })
    }
    #endif

    private func submitFriendAcceptance(_ record: FriendAcceptanceRecord, request: IncomingFriendEvent,
                                        privacy: FriendPrivacy, permitted: () -> Bool) async -> FriendRequestOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !discoveringFriend, !submittingFriend, !workingContactEdit, let packet = request.protectedPacket,
              inbox?.ownsPendingAcceptance(record, request: request) == true,
              permitted() else { return .notSubmitted }
        let leaseToken = lease
        submittingFriend = true
        activeScopedSends += 1
        defer { submittingFriend = false; activeScopedSends -= 1 }
        var contact: [String: Any] = [
            "account":account, "operation":record.operation, "peer":record.peer,
            "server_id":record.serverID, "packet":packet.base64EncodedString()
        ]
        if let fields = privacy.wire { contact["privacy"] = fields }
        do {
            let reply = try await owner.call(["action":"accept_incoming_friend", "intent":contact])
            if current(owner, leaseToken), reply.error == "approval_required" {
                retire(as: .failed(issue(reply.error)))
            }
            switch reply.kind {
            case "friend_request_accepted": return .accepted
            case "not_submitted": return .notSubmitted
            case "rejected": return .rejected
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func refreshDirectory() async {
        guard let owner = link, let inbox, inbox.directoryStatus != .loading else { return }
        let request = lease, generation = receptionGeneration
        guard generation != 0, receiving(owner, request, generation) else { return }
        await syncDirectory(owner, inbox: inbox, request: request, generation: generation, pageLimit: 4)
        // A stale inventory page alone cannot restore a removed relationship.
        // Resolve a few returning IDs with authenticated full contact reads.
        guard current(owner, request), self.inbox === inbox, !Task.isCancelled,
              inbox.directoryStatus == .updated || inbox.directoryStatus == .partial else { return }
        for peer in inbox.contactsReappearingInDirectory().prefix(4) {
            guard receiving(owner, request, generation), !workingContactEdit else { return }
            _ = try? await loadContactRemoval(peer)
        }
    }

    private func syncDirectory(_ owner: NativeLink, inbox: DemoStore, request: UUID, generation: UInt64, pageLimit: Int) async {
        func allowed() -> Bool { receiving(owner, request, generation) && self.inbox === inbox }
        guard allowed(), inbox.directoryStatus != .loading else { return }
        await inbox.refreshDirectory(pageLimit: pageLimit, authorized: allowed) { cursor in
            guard allowed() else { throw NativeIssue.unavailable }
            let reply = try await owner.call(["action": "directory", "generation": generation,
                                               "contacts": cursor.contacts, "rooms": cursor.rooms])
            guard allowed(), self.acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "directory", let directory = reply.directory else { throw NativeIssue.invalidReply }
            return directory
        }
        guard allowed() else { return }
        directoryInventory.completed(inbox.directoryStatus, at: .now)
        if inbox.directoryStatus == .updated || (pageLimit > 1 && inbox.directoryStatus == .partial) {
            directoryNameRound = UUID()
        }
    }

    func forgetRemarkSelection() {
        remarkSnapshot = nil
        remarkEpoch = UUID()
    }

    func loadContactRemark(_ peer: String, permitted: () -> Bool = { true }) async throws -> ContactRemarkSnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetRemarkSelection()
        let generation = remarkEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_remark", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == remarkEpoch, permitted(),
              reply.kind == "remark", let observation = reply.remark,
              observation.profile.id == peer, observation.isValid,
              inbox.observeContactRemark(observation, requested: peer)
        else { throw NativeIssue.unavailable }
        remarkSnapshot = observation
        return observation
    }

    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult {
        await submitContactRemark(claim, permitted: { true })
    }

    func submitReviewedContactRemark(_ claim: ContactRemarkAttempt, scope: UUID, store: DemoStore,
                                     permitted: () -> Bool) async -> ContactRemarkResult {
        await submitContactRemark(claim, permitted: { self.summaryDeliveryScope(store: store) == scope && permitted() })
    }

    private func submitContactRemark(_ claim: ContactRemarkAttempt, permitted: () -> Bool) async -> ContactRemarkResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              remarkSnapshot?.profile.id == claim.peer, remarkSnapshot?.version == claim.expectedVersion,
              inbox?.ownsPendingRemark(claim) == true, permitted() else { return .init(.notSubmitted) }
        let request = lease
        let generation = remarkEpoch
        remarkSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_remark", "intent":[
                "account":account, "peer":claim.peer, "operation":claim.operation,
                "expected_version":claim.expectedVersion, "desired":claim.desired
            ]])
            guard reply.kind == "remark_outcome", let result = reply.remarkOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: claim)
            if current(owner, request), result.approvalRequired {
                retire(as: .failed(issue("approval_required")))
            } else if current(owner, request), generation == remarkEpoch,
                      checked.status == .stale || checked.status == .confirmed {
                remarkSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetPrivacySelection() {
        privacySnapshot = nil
        privacyEpoch = UUID()
    }

    func loadContactPrivacy(_ peer: String, permitted: () -> Bool = { true }) async throws -> ContactPrivacySnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetPrivacySelection()
        let generation = privacyEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_contact_privacy", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == privacyEpoch, permitted(),
              reply.kind == "contactPrivacy", let observation = reply.contactPrivacy,
              observation.peer == peer, observation.isValid,
              inbox.observeContactPrivacy(observation, requested: peer) else { throw NativeIssue.unavailable }
        privacySnapshot = observation
        return observation
    }

    func submitContactPrivacy(_ claim: ContactPrivacyAttempt) async -> ContactPrivacyResult {
        await submitContactPrivacy(claim, permitted: { true })
    }

    func submitReviewedContactPrivacy(_ claim: ContactPrivacyAttempt, scope: UUID, store: DemoStore,
                                      permitted: () -> Bool) async -> ContactPrivacyResult {
        await submitContactPrivacy(claim, permitted: { self.summaryDeliveryScope(store: store) == scope && permitted() })
    }

    private func submitContactPrivacy(_ claim: ContactPrivacyAttempt, permitted: () -> Bool) async -> ContactPrivacyResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              privacySnapshot?.peer == claim.peer, privacySnapshot?.version == claim.expectedVersion,
              inbox?.ownsPendingPrivacy(claim) == true, permitted() else { return .init(.notSubmitted) }
        let request = lease
        let generation = privacyEpoch
        privacySnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_contact_privacy", "intent":[
                "account":account, "peer":claim.peer, "operation":claim.operation,
                "expected_version":claim.expectedVersion, "desired":claim.desired.selectionWire
            ]])
            guard reply.kind == "privacy_outcome", let result = reply.privacyOutcome else { return .init(.needsReview) }
            let checked = result.checked(for: claim)
            if current(owner, request), result.approvalRequired {
                retire(as: .failed(issue("approval_required")))
            } else if current(owner, request), generation == privacyEpoch,
                      checked.status == .stale || checked.status == .confirmed || checked.status == .partial {
                privacySnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetRemovalSelection() {
        removalSnapshot = nil
        removalEpoch = UUID()
    }

    func loadContactRemoval(_ peer: String) async throws -> ContactRemovalSnapshot {
        try await loadContactRemoval(peer, permitted: { true })
    }

    func loadContactRemoval(_ peer: String, permitted: () -> Bool) async throws -> ContactRemovalSnapshot {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ContactRemarkSnapshot.validPeer(peer), peer != account, inbox.isKnownIdentity(peer),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetRemovalSelection()
        let generation = removalEpoch
        let scope = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action":"open_contact_removal", "peer":peer])
        guard acceptsRead(reply, owner: owner, request: scope), generation == removalEpoch, permitted(),
              reply.kind == "contactRemoval", let observation = reply.contactRemoval,
              observation.peer == peer, observation.isValid,
              inbox.observeContactRemoval(observation, requested: peer) else { throw NativeIssue.unavailable }
        removalSnapshot = observation
        return observation
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt) async -> ContactRemovalResult {
        await submitContactRemoval(attempt, permitted: { true })
    }

    func submitContactRemoval(_ attempt: ContactRemovalAttempt, permitted: () -> Bool) async -> ContactRemovalResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              removalSnapshot?.peer == attempt.peer, removalSnapshot?.version == attempt.expectedVersion,
              removalSnapshot?.member == true, inbox?.ownsPendingRemoval(attempt) == true, permitted()
        else { return .init(.notSubmitted) }
        let request = lease
        let generation = removalEpoch
        removalSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"submit_contact_removal", "intent":[
                "account":account, "peer":attempt.peer, "operation":attempt.operation,
                "expected_version":attempt.expectedVersion
            ]])
            guard reply.kind == "removal_outcome", let result = reply.removalOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt)
            if current(owner, request), result.approvalRequired {
                retire(as: .failed(issue("approval_required")))
            } else if current(owner, request), generation == removalEpoch, checked.status == .stale {
                removalSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func submitGroupCreation(_ attempt: GroupCreationAttempt) async -> GroupCreationResult {
        await submitGroupCreation(attempt, permitted: { true })
    }

    func submitReviewedGroupCreation(_ attempt: GroupCreationAttempt, scope: UUID, store: DemoStore,
                                     permitted: () -> Bool) async -> GroupCreationResult {
        await submitGroupCreation(attempt, permitted: { self.summaryDeliveryScope(store: store) == scope && permitted() })
    }

    private func submitGroupCreation(_ attempt: GroupCreationAttempt, permitted: () -> Bool) async -> GroupCreationResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              inbox?.ownsPendingGroupCreation(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        var intent: [String: Any] = ["account":account, "operation":attempt.operation, "members":attempt.draft.members]
        if let name = attempt.draft.name { intent["name"] = name }
        do {
            let reply = try await owner.call(["action":"create_chatroom", "intent":intent])
            guard reply.kind == "group_creation", let result = reply.groupCreation
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt)
            if current(owner, request), checked.approvalRequired {
                retire(as: .failed(issue("approval_required")))
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func forgetGroupManagementSelection() {
        groupManagementSnapshot = nil
        groupManagementEpoch = UUID()
    }

    func loadGroupManagement(_ room: String, permitted: () -> Bool = { true }) async throws -> GroupManagementSnapshot? {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              GroupCreationDraft.validRoom(room), inbox.isKnownIdentity(room),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetGroupManagementSelection()
        let generation = groupManagementEpoch
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let checkingDeparture = inbox.isGroupDeparturePending(room) || inbox.isGroupDeparted(room)
        let reply = try await owner.call(["action": "open_group_management", "room": room,
                                          "check_departure": checkingDeparture])
        guard acceptsRead(reply, owner: owner, request: request), generation == groupManagementEpoch, permitted(),
              reply.kind == "groupManagement", let read = reply.groupManagement
        else { throw NativeIssue.unavailable }
        if let departed = read.departedRoom {
            guard checkingDeparture, departed == room, read.snapshot == nil,
                  inbox.rememberGroupDeparture(requested: room) else { throw NativeIssue.unavailable }
            return nil
        }
        guard let observed = read.snapshot, inbox.rememberGroupManagement(observed, requested: room) else {
            throw NativeIssue.unavailable
        }
        groupManagementSnapshot = observed
        return observed
    }

    func submitGroupEdit(_ attempt: GroupEditAttempt) async -> GroupEditResult {
        await submitGroupEdit(attempt, permitted: { true })
    }

    func submitReviewedGroupEdit(_ attempt: GroupEditAttempt, scope: UUID, store: DemoStore,
                                 permitted: () -> Bool) async -> GroupEditResult {
        await submitGroupEdit(attempt, permitted: { self.summaryDeliveryScope(store: store) == scope && permitted() })
    }

    private func submitGroupEdit(_ attempt: GroupEditAttempt, permitted: () -> Bool) async -> GroupEditResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              (attempt.change.kind != .leave || activeScopedSends == 0),
              groupManagementSnapshot?.version == attempt.expectedVersion,
              groupManagementSnapshot?.room == attempt.change.room,
              groupManagementSnapshot?.permits(attempt.change, own: account) == true,
              inbox?.ownsPendingGroupEdit(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let generation = groupManagementEpoch
        let request = lease
        groupManagementSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action": "edit_group", "intent": [
                "account": account, "operation": attempt.operation, "expected_version": attempt.expectedVersion,
                "change": attempt.change.wire
            ]])
            guard reply.kind == "group_edit", let outcome = reply.groupEdit else { return .init(.needsReview) }
            let result = outcome.checked(for: attempt, own: account)
            if current(owner, request), result.approvalRequired { retire(as: .failed(issue("approval_required"))) }
            else if current(owner, request), generation == groupManagementEpoch,
                    result.status == .confirmed || result.status == .stale {
                groupManagementSnapshot = result.observed
            }
            return result
        } catch { return .init(.needsReview) }
    }

    func forgetThreadPreferenceSelection() {
        threadPreferenceSnapshot = nil
        threadPreferenceEpoch = UUID()
    }

    func loadThreadPreferences(_ id: String, permitted: () -> Bool = { true }) async throws -> ThreadPreferences {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              ThreadPreferences.validThread(id), inbox.canMessageIdentity(id),
              !workingContactEdit, !syncing, !submittingFriend, permitted() else { throw NativeIssue.unavailable }
        forgetThreadPreferenceSelection()
        let generation = threadPreferenceEpoch
        let request = lease
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        let reply = try await owner.call(["action": "open_thread_preferences", "thread": id])
        guard acceptsRead(reply, owner: owner, request: request), generation == threadPreferenceEpoch, permitted(),
              reply.kind == "threadPreferences", let read = reply.threadPreferences,
              inbox.rememberThreadPreferences(read, requested: id) else { throw NativeIssue.unavailable }
        threadPreferenceSnapshot = read
        return read
    }

    func submitThreadPreference(_ attempt: ThreadPreferenceAttempt) async -> ThreadPreferenceResult {
        await submitThreadPreference(attempt, permitted: { true })
    }

    func submitReviewedThreadPreference(_ attempt: ThreadPreferenceAttempt, scope: UUID, store: DemoStore,
                                        permitted: () -> Bool) async -> ThreadPreferenceResult {
        await submitThreadPreference(attempt, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permitted()
        })
    }

    private func submitThreadPreference(_ attempt: ThreadPreferenceAttempt,
                                        permitted: () -> Bool) async -> ThreadPreferenceResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !workingContactEdit, !syncing, !submittingFriend,
              let selected = threadPreferenceSnapshot, selected.version == attempt.expectedVersion,
              selected.thread == attempt.thread, selected.supports(attempt.kind),
              selected.value(attempt.kind) == !attempt.value,
              selected.unfolds(attempt.kind, to: attempt.value) == attempt.requireUnfold,
              inbox?.ownsThreadPreference(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation) }
        let generation = threadPreferenceEpoch
        let request = lease
        threadPreferenceSnapshot = nil
        workingContactEdit = true
        activeScopedSends += 1
        defer { workingContactEdit = false; activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"edit_thread_preference", "intent":[
                "account":account, "thread":attempt.thread, "operation":attempt.operation,
                "expected_version":attempt.expectedVersion, "kind":attempt.kind.rawValue,
                "value":attempt.value, "require_unfold":attempt.requireUnfold
            ]])
            guard reply.kind == "thread_preference_outcome", let result = reply.threadPreferenceOutcome
            else { return .init(.needsReview) }
            let checked = result.checked(for: attempt, own: account)
            if current(owner, request), checked.approvalRequired { retire(as: .failed(issue("approval_required"))) }
            else if current(owner, request), generation == threadPreferenceEpoch,
                    checked.status == .confirmed || checked.status == .stale {
                threadPreferenceSnapshot = checked.observed
            }
            return checked
        } catch { return .init(.needsReview) }
    }

    func submitConversationRead(_ attempt: ConversationReadAttempt) async -> ConversationReadResult {
        await submitConversationRead(attempt, permitted: { true })
    }

    func reviewedReadScope(store: DemoStore) -> UUID? {
        guard !submittingFriend else { return nil }
        return summaryDeliveryScope(store: store)
    }

    func submitReviewedConversationRead(_ attempt: ConversationReadAttempt, scope: UUID, store: DemoStore,
                                        permitted: () -> Bool) async -> ConversationReadResult {
        await submitConversationRead(attempt, permitted: {
            self.reviewedReadScope(store: store) == scope && permitted()
        })
    }

    private func submitConversationRead(_ attempt: ConversationReadAttempt,
                                        permitted: () -> Bool) async -> ConversationReadResult {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, !workingContactEdit, !submittingFriend,
              inbox?.ownsConversationRead(attempt) == true, permitted()
        else { return .init(.notSubmitted, operation: attempt.operation, boundary: attempt.boundary) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action":"notify_conversation_read","intent":[
                "account":account, "confirmed_thread":attempt.boundary.thread, "operation":attempt.operation,
                "boundary":attempt.boundary.wire
            ]])
            guard reply.kind == "conversation_read", let outcome = reply.readOutcome else { return .init(.needsReview) }
            let checked = outcome.checked(for: attempt)
            if current(owner, request), checked.approvalRequired { retire(as: .failed(issue("approval_required"))) }
            return checked
        } catch { return .init(.needsReview) }
    }

    func refreshConversationMetadata(_ peers: [String], for inbox: DemoStore) async -> Set<String> {
        let batches = ConversationMetadataPass.batches(peers)
        guard !batches.isEmpty, !updatingConversationMetadata, let owner = link else { return [] }
        let request = lease, generation = receptionGeneration
        func ready() -> Bool {
            guard receiving(owner, request, generation), self.inbox === inbox,
                  !syncing, activeScopedSends == 0, !workingContactEdit, !updatingContactChanges,
                  !updatingDirectoryNames, incomingCallNotice == nil, incomingConference == nil else { return false }
            #if os(iOS)
            guard voiceDisplay == nil, !avatarInFlight else { return false }
            #endif
            return true
        }
        guard ready() else { return [] }
        updatingConversationMetadata = true
        defer {
            if current(owner, request), receptionGeneration == generation { updatingConversationMetadata = false }
        }
        var attempted = Set<String>()
        for batch in batches {
            guard ready() else { break }
            let active = batch.filter { inbox.isKnownIdentity($0) && inbox.needsConversationMetadata($0) }
            if active.isEmpty { continue }
            var baseline: [String: ContactProfile] = [:]
            for peer in active { baseline[peer] = inbox.snapshot.directory?.contacts[peer] }
            guard let reply = try? await owner.call(["action":"conversation_contacts", "generation":generation, "peers":active]),
                  receiving(owner, request, generation), self.inbox === inbox,
                  acceptsRead(reply, owner: owner, request: request) else { break }
            if reply.error == "rejected" || reply.error == "invalid_page" {
                attempted.formUnion(active)
                continue
            }
            guard reply.kind == "conversation_contacts", let contacts = reply.conversationContacts else { break }
            if inbox.rememberConversationContacts(contacts, requested: Set(active), baseline: baseline) {
                attempted.formUnion(active)
            }
        }
        return attempted
    }

    func refreshContact(_ peer: String) async -> Bool {
        guard phase == .connected, peer != Chat.fileTransferID, let owner = link,
              let inbox, inbox.isKnownIdentity(peer) else { return false }
        let request = lease
        do {
            let reply = try await owner.call(["action": "contact", "peer": peer])
            guard acceptsRead(reply, owner: owner, request: request), reply.kind == "contact", let card = reply.contact else {
                return false
            }
            guard inbox.rememberContact(card, requested: peer) else { return false }
            #if os(iOS)
            avatarDiskCache?.invalidate(.init(peer: peer, room: nil))
            avatarCache.invalidate { $0.peer == peer }
            avatarEpoch = UUID()
            #endif
            return true
        } catch { return false }
    }

    private func refreshGroupAnnouncement(_ room: String, owner: NativeLink, inbox: DemoStore,
                                          lease request: UUID, generation: UInt64) async {
        guard receiving(owner, request, generation), self.inbox === inbox, inbox.groupAnnouncementNeedsRefresh(room),
              inbox.canReadLocalThread(room) else { return }
        guard let reply = try? await owner.call(["action": "group_announcement", "room": room, "generation": generation]),
              receiving(owner, request, generation), self.inbox === inbox,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "group_announcement", let detail = reply.groupAnnouncement
        else { return }
        _ = inbox.rememberGroupAnnouncement(detail, requested: room)
    }

    func refreshRoster(_ room: String, foreground: UInt64? = nil) async -> Bool {
        guard phase == .connected, let owner = link, let inbox,
              room.hasSuffix("@chatroom"), inbox.isKnownIdentity(room) else { return false }
        let request = lease
        guard foreground.map({ receiving(owner, request, $0) }) ?? true else { return false }
        do {
            let reply = try await owner.call(["action": "roster", "room": room])
            guard !Task.isCancelled, foreground.map({ receiving(owner, request, $0) }) ?? true,
                  self.inbox === inbox, acceptsRead(reply, owner: owner, request: request),
                  reply.kind == "roster", let roster = reply.roster else {
                return false
            }
            guard inbox.rememberRoster(roster, requested: room) else { return false }
            #if os(iOS)
            avatarCache.invalidate { $0.room == room || $0.peer == room }
            avatarEpoch = UUID()
            #endif
            return true
        } catch { return false }
    }

    func previewPicture(_ key: MessageKey, using variant: PictureVariant, reservation: UInt64? = nil,
                        quoted: Bool = false, permits: () -> Bool = { true }) async throws -> PicturePresentation {
        guard permits() else { throw NativeIssue.unavailable }
        func source(_ store: DemoStore) -> AttachedPicture? {
            quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
        }
        if reservation == nil {
            if !quoted, let cached = cachedMedia(key, kind: .preview(variant)), case .preview(let image) = cached.copy { return image }
            await yieldAutomaticMedia()
        }
        guard permits(), !Task.isCancelled, phase == .connected, reservation == nil || (!syncing && activeScopedSends == 0),
              let owner = link, let inbox,
              let image = source(inbox), image.variants.contains(variant),
              let packet = image.protectedPacket else { throw NativeIssue.unavailable }
        let tracked = reservation == nil ? trackDownload(.attachment(key, kind: .preview(variant), quoted: quoted)) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        var control: [String: Any] = ["media": pictureLookup(key, packet: packet), "variant": variant.rawValue]
        if let reservation { control["reservation"] = reservation }
        let reply = try await owner.picturePreview(control)
        guard permits(), acceptsRead(reply, owner: owner, request: request), !Task.isCancelled,
              source(inbox) == image, reply.kind == "image" else {
            throw NativeIssue.invalidReply
        }
        let payload: PicturePreviewPayload
        switch (reply.imagePreview, reply.pictureMotion) {
        case (let still?, nil): payload = .still(still, limited: reply.previewLimited == true)
        case (nil, let motion?) where reply.previewLimited != true: payload = .motion(motion)
        default: throw NativeIssue.invalidReply
        }
        let rendered = try await payload.presentation()
        guard permits(), !Task.isCancelled, acceptsRead(reply, owner: owner, request: request),
              source(inbox) == image else { throw NativeIssue.unavailable }
        if reservation == nil && !quoted { clearAutomaticIssue(key, kind: .preview(variant)) }
        verifiedForTasks = true
        return rendered
    }

    private func pictureLookup(_ key: MessageKey, packet: Data) -> [String: String] {
        ["thread": key.threadID, "server_id": key.serverOrLocalID, "packet": packet.base64EncodedString()]
    }

    /// Derive availability and the optional length from the bound packet,
    /// including older inboxes that projected only compressed copies.
    func originalPictureOffer(_ key: MessageKey, quoted: Bool = false) -> OriginalPictureOffer? {
        guard phase == .connected, let inbox,
              let packet = (quoted ? inbox.quotedMedia(for: key)?.image : inbox.picture(for: key))?.protectedPacket,
              let data = try? JSONSerialization.data(withJSONObject: [
                "account": account, "image": pictureLookup(key, packet: packet)
              ]) else { return nil }
        let info = data.withUnsafeBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            return xm_original_picture_offer(bytes.baseAddress, bytes.count)
        }
        return OriginalPictureOffer(bridgeCode: info)
    }

    func downloadOriginalPicture(_ key: MessageKey, into staging: AttachmentStaging, automatic: Bool = false,
                                 quoted: Bool = false, permits: () -> Bool = { true }) async throws
        -> StagedOriginalPicture {
        func source(_ store: DemoStore) -> AttachedPicture? {
            quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
        }
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia() }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, activeScopedSends == 0, staging.name == StagedOriginalPicture.stagingName,
              let offer = source(inbox), let packet = offer.protectedPacket,
              originalPictureOffer(key, quoted: quoted)?.boundary == staging.boundary else { throw NativeIssue.unavailable }
        let tracked = !automatic ? trackDownload(.attachment(key, kind: .original, quoted: quoted), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let reply = try await owner.streamFile(pictureLookup(key, packet: packet), into: staging, kind: .originalPicture)
        guard permits(), !Task.isCancelled, acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              source(inbox) == offer, reply.kind == "verifiedPicture",
              let receipt = reply.verifiedPicture else { throw NativeIssue.unavailable }
        let copy = try StagedOriginalPicture(staging: staging, receipt: receipt)
        if !automatic && !quoted { clearAutomaticIssue(key, kind: .original) }
        verifiedForTasks = true
        return copy
    }

    func loadForwarded(_ key: MessageKey) async throws -> ForwardedText {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, !readingForward, let stub = inbox.forwarded(for: key),
              let packet = stub.protectedPacket, stub.isValid else { throw NativeIssue.unavailable }
        let request = lease
        readingForward = true
        activeScopedSends += 1
        defer {
            readingForward = false
            activeScopedSends -= 1
        }
        let reply = try await owner.call([
            "action": "forwarded", "thread": key.threadID, "server_id": key.serverOrLocalID,
            "packet": packet.base64EncodedString()
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled,
              self.inbox === inbox, inbox.forwarded(for: key) == stub,
              reply.kind == "forwarded", let text = reply.forwarded, text.isValid else { throw NativeIssue.unavailable }
        _ = inbox.retainForwarded(text, for: key, expected: stub)
        return text
    }

    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome {
        await recall(target, confirmedThread: confirmedThread, permitted: { true })
    }

    #if os(iOS)
    func recallReviewedMessage(_ target: RecallTarget, confirmedThread: String, scope: UUID,
                               store: DemoStore, permits: () -> Bool) async -> RecallOutcome {
        await recall(target, confirmedThread: confirmedThread, permitted: {
            self.summaryDeliveryScope(store: store) == scope &&
                store.canReadLocalThread(confirmedThread) && permits()
        })
    }
    #endif

    private func recall(_ target: RecallTarget, confirmedThread: String, permitted: () -> Bool) async -> RecallOutcome {
        guard phase == .connected, let owner = link, !syncing, !Task.isCancelled,
              target.source.account == account, target.key.threadID == confirmedThread,
              inbox?.ownsPendingRecall(target) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action": "recall", "intent": [
                "account": account, "recipient": target.key.threadID,
                "confirmed_recipient": confirmedThread, "server_id": target.key.serverOrLocalID,
                "source_operation": target.source.operation, "local_id": target.source.clientID,
                "created_at": target.source.createdAt
            ]])
            // The frozen store retains the result for this exact request,
            // even if the UI disconnected while the service was replying.
            switch reply.kind {
            case "recall_accepted": return .accepted
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        guard intent.delivery.keywordTestRevision == nil else { return .notSubmitted }
        return await submitText(intent, authorized: { true })
    }

    private func submitText(_ intent: TextSubmission, authorized: () -> Bool) async -> TextSubmissionOutcome {
        await yieldAutomaticMedia()
        guard authorized(), !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.account == account, inbox?.canMessageIdentity(intent.confirmedRecipient) == true,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        let isScoped = intent.quote != nil || !intent.mentions.isEmpty || intent.mentionEveryone || intent.delivery.keywordTestRevision != nil
        if isScoped {
            guard !syncing, inbox?.permitsMentions(intent.mentions, in: intent.confirmedRecipient,
                                                  everyone: intent.mentionEveryone) == true,
                  !intent.mentionEveryone || inbox?.ownsPendingMentionEveryone(intent) == true else {
                return .notSubmitted
            }
        }
        var command: [String: Any] = [
                "action": "send_text",
                "operation": intent.delivery.operation,
                "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt,
                "account": account,
                "recipient": intent.delivery.recipient,
                "confirmed_recipient": intent.confirmedRecipient,
                "body": intent.body,
                "mentions": intent.mentions,
                "mention_everyone": intent.mentionEveryone,
        ]
        if let original = intent.quote {
            guard !syncing, original.key.threadID == intent.confirmedRecipient,
                  inbox?.quoteOriginal(original.key) == original else { return .notSubmitted }
            var quote: [String: Any] = [
                "thread": original.key.threadID, "server_id": original.key.serverOrLocalID,
                "body": original.body, "sent_at": original.sentAt, "outgoing": original.outgoing,
            ]
            if let sender = original.groupSenderID { quote["group_sender"] = sender }
            command["quote"] = quote
        }
        if isScoped { activeScopedSends += 1 }
        defer { if isScoped { activeScopedSends -= 1 } }
        do {
            let reply = try await owner.call(command)
            // Even if the user disconnected, retain a correlated receipt in
            // the old account's outbox. It cannot update another account.
            switch reply.kind {
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func attachmentStagingScope(in store: DemoStore, recipient: String) -> UUID? {
        guard phase == .connected, inbox === store, link != nil,
              store.canMessageIdentity(recipient) else { return nil }
        return lease
    }

    func attachmentBatchScope(in store: DemoStore, recipient: String) -> UUID? {
        guard appInForeground else { return nil }
        return attachmentStagingScope(in: store, recipient: recipient)
    }

    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome {
        await submitPicture(intent, permitted: { intent.delivery.mcpPictureFingerprint == nil })
    }

    func submitReviewedPicture(_ intent: PictureSubmission, scope: UUID, store: DemoStore, operation: String,
                               recipient: String, prepared: MCPPreparedPicture, permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitPicture(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permitted() &&
                store.ownsMCPPicture(intent, operation: operation, to: recipient, prepared: prepared)
        })
    }

    private func submitPicture(_ intent: PictureSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingPicture(intent) == true, permitted() else { return .notSubmitted }
        let control: [String: Any] = [
            "operation": intent.delivery.operation,
            "client_id": intent.delivery.clientID,
            "created_at": intent.delivery.createdAt,
            "account": account,
            "recipient": intent.delivery.recipient,
            "confirmed_recipient": intent.confirmedRecipient
        ]
        if let original = intent.picture.original {
            guard !syncing, activeScopedSends == 0, diskFileSignal == nil,
                  original.staging.ready, let signal = try? FileTransferSignal() else { return .notSubmitted }
            let size = original.staging.expectedBytes
            return await runDiskTransfer(owner: owner, signal: signal, operation: intent.delivery.operation,
                                         recipient: intent.confirmedRecipient, size: size) {
                try await owner.sendDiskFile([
                    "picture": control, "byte_count": size, "sha256": original.sha256
                ], staging: original.staging, signal: signal, picture: intent.picture)
            }
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(control, binary: .picture(intent.picture))
            // A receipt belongs to this old account's row even if it arrived
            // just after disconnect. Do not replay an ambiguous handoff.
            switch reply.kind {
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func downloadFile(_ key: MessageKey, into staging: AttachmentStaging, automatic: Bool = false, permits: () -> Bool = { true }) async throws {
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia() }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, activeScopedSends == 0,
              let file = inbox.file(for: key), let packet = file.protectedPacket,
              file.byteCount == staging.expectedBytes, file.name == staging.name, file.isValid else {
            throw NativeIssue.unavailable
        }
        let tracked = !automatic ? trackDownload(.media(.init(key: key, kind: .file)), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let reply = try await owner.streamFile([
            "thread":key.threadID, "server_id":key.serverOrLocalID, "packet":packet.base64EncodedString()
        ], into: staging)
        guard permits(), acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              inbox.file(for: key) == file, !Task.isCancelled,
              reply.kind == "verifiedFile", let verified = reply.verifiedFile,
              staging.matches(verified) else { throw NativeIssue.unavailable }
        if !automatic { clearAutomaticIssue(key, kind: .file) }
        verifiedForTasks = true
    }

    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome {
        await submitFile(intent, permitted: { intent.delivery.mcpFileFingerprint == nil })
    }

    func submitReviewedFile(_ intent: FileSubmission, scope: UUID, store: DemoStore, operation: String,
                            recipient: String, identity: MCPFileIdentity, permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitFile(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permitted() &&
                store.ownsMCPFile(intent, operation: operation, to: recipient, identity: identity)
        })
    }

    private func submitFile(_ intent: FileSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.phase == .submitting, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call([
                "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt, "account": account,
                "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient,
                "name": intent.file.name
            ], binary: .file(intent.file))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func downloadChannels(_ key: MessageKey, onBytes: ((UInt64) -> Void)? = nil,
                          permits: @escaping () -> Bool = { true }) async throws -> StagedChannelsVideo {
        guard permits(), !Task.isCancelled, appInForeground, phase == .connected, let owner = link, let inbox,
              !syncing, activeScopedSends == 0, let card = inbox.channelsCard(for: key),
              let source = ChannelsVideoSource(account: account, key: key, card: card)
        else { throw NativeIssue.unavailable }
        let tracked = trackDownload(.channels(key))
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease, generation = receptionGeneration
        func ownsCopy() -> Bool {
            permits() && receiving(owner, request, generation) && self.inbox === inbox &&
                source.matches(account: account, key: key, card: inbox.channelsCard(for: key))
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let signal = try FileTransferSignal()
        let monitor = Task {
            var last: UInt64 = 0
            while !Task.isCancelled {
                guard ownsCopy() else { signal.cancel(); return }
                let received = signal.progress
                if received > last && received <= UInt64(PrivateClip.channelsMaxBytes) {
                    onBytes?(received)
                    last = received
                }
                do { try await Task.sleep(for: .milliseconds(175)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        let bytes = try await owner.fetchMedia([
            "thread": key.threadID, "server_id": key.serverOrLocalID, "packet": source.packet.base64EncodedString()
        ], kind: .channels, transfer: signal)
        guard ownsCopy() else { throw NativeIssue.unavailable }
        let worker = Task.detached(priority: .userInitiated) {
            try await StagedChannelsVideo.stageFromVerifiedResponse(bytes, source: source)
        }
        let copy = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard ownsCopy(), copy.staging.ready else { throw NativeIssue.unavailable }
        verifiedForTasks = true
        return copy
    }

    func downloadVideo(_ key: MessageKey, copy: VideoKind, into staging: AttachmentStaging, automatic: Bool = false, permits: () -> Bool = { true }) async throws
        -> VideoFileReceipt.Format {
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia() }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, activeScopedSends == 0,
              let video = inbox.video(for: key), let packet = video.protectedPacket,
              let offered = video.copies.first(where: { $0.kind == copy }),
              offered.byteCount == staging.expectedBytes, staging.name == "movie.part" else {
            throw NativeIssue.unavailable
        }
        let tracked = !automatic ? trackDownload(.media(.init(key: key, kind: .movie(copy))), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let reply = try await owner.streamFile([
            "thread": key.threadID, "server_id": key.serverOrLocalID, "packet": packet.base64EncodedString(),
            "copy": copy.rawValue
        ], into: staging, kind: .video)
        guard permits(), acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              inbox.video(for: key) == video, !Task.isCancelled,
              reply.kind == "verifiedVideo", let verified = reply.verifiedVideo,
              staging.matches(verified.file) else { throw NativeIssue.unavailable }
        if !automatic { clearAutomaticIssue(key, kind: .movie(copy)) }
        verifiedForTasks = true
        return verified.format
    }

    func cancelDiskFileSend(in thread: String) {
        guard let progress = diskFileProgress, progress.recipient == thread, progress.stage < 5 else { return }
        diskFileSignal?.cancel()
    }

    func submitDiskFile(_ intent: DiskFileSubmission) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, activeScopedSends == 0, diskFileSignal == nil,
              inbox?.ownsPendingDiskFile(intent) == true,
              let signal = try? FileTransferSignal() else { return .notSubmitted }
        let operation = intent.delivery.operation
        let id = intent.confirmedRecipient
        let size = intent.file.staging.expectedBytes
        return await runDiskTransfer(owner: owner, signal: signal, operation: operation, recipient: id, size: size) {
            try await owner.sendDiskFile([
                "operation":operation,"client_id":intent.delivery.clientID,"created_at":intent.delivery.createdAt,
                "account":account,"recipient":intent.delivery.recipient,"confirmed_recipient":id,
                "name":intent.file.staging.name,"byte_count":size,"sha256":intent.file.sha256
            ], staging: intent.file.staging, signal: signal)
        }
    }

    func hasCompletedUpload(_ review: FailedFileRetry, in store: DemoStore) -> Bool {
        shortcutDraftScope(store: store) != nil && review.original.completedUploadPending == true &&
            completedUploadOffers.contains { $0.operation == review.original.operation && $0.deadline > .now }
    }

    private func rememberCompletedUpload(_ operation: String, deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(300))) {
        completedUploadOffers.removeAll { $0.operation == operation || $0.deadline <= .now }
        guard deadline > .now else { return }
        completedUploadOffers.append((operation, deadline))
        if completedUploadOffers.count > 8 { completedUploadOffers.removeFirst() }
    }

    func submitCompletedUpload(_ intent: TextDelivery, review: FailedFileRetry, scope: UUID, store: DemoStore,
                               permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, permitted(), shortcutDraftScope(store: store) == scope,
              !syncing, activeScopedSends == 0, let owner = link,
              store.ownsCompletedUploadSubmission(intent, reviewed: review), let size = review.file.byteCount,
              let offer = completedUploadOffers.first(where: { $0.operation == intent.operation && $0.deadline > .now })
        else { return .notSubmitted }
        completedUploadOffers.removeAll { $0.operation == intent.operation }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call([
                "action": "resume_completed_file", "intent": [
                    "operation": intent.operation, "client_id": intent.clientID, "created_at": intent.createdAt,
                    "account": account, "recipient": intent.recipient, "confirmed_recipient": review.key.threadID,
                    "name": review.file.name, "byte_count": size, "sha256": review.sha256
                ]
            ])
            switch reply.kind {
            case "file_upload_ready":
                if current(owner, scope), appInForeground { rememberCompletedUpload(intent.operation, deadline: offer.deadline) }
                return .completedFileUpload
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    private func runDiskTransfer(owner: NativeLink, signal: FileTransferSignal, operation: String,
                                 recipient id: String, size: UInt64,
                                 submit: () async throws -> NativeReply) async -> TextSubmissionOutcome {
        let request = lease
        diskFileSignal = signal
        diskFileProgress = .init(recipient: id, operation: operation, total: size, bytes: 0, stage: 1)
        activeScopedSends += 1
        let observer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, self.current(owner, request), self.diskFileProgress?.operation == operation else { return }
                let packed = signal.progress
                let stage = UInt8(packed >> 56)
                if stage > 0 {
                    self.diskFileProgress = .init(recipient: id, operation: operation, total: size,
                                                  bytes: min(size, packed & 0x00ff_ffff_ffff_ffff), stage: stage)
                }
            }
        }
        defer {
            observer.cancel()
            activeScopedSends -= 1
            if diskFileSignal === signal { diskFileSignal = nil; diskFileProgress = nil }
        }
        do {
            let receipt = try await submit()
            switch receipt.kind {
            case "file_upload_ready":
                if current(owner, request), appInForeground { rememberCompletedUpload(operation) }
                return .completedFileUpload
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch NativeIssue.sourceCannotOpen {
            return .notSubmitted
        } catch {
            return .needsReview
        }
    }

    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome {
        await submitVideo(intent, permitted: { intent.delivery.mcpVideoFingerprint == nil })
    }

    func submitReviewedVideo(_ intent: VideoSubmission, scope: UUID, store: DemoStore, operation: String,
                             recipient: String, prepared: MCPPreparedVideo, permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitVideo(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permitted() &&
                store.ownsMCPVideo(intent, operation: operation, to: recipient, prepared: prepared)
        })
    }

    private func submitVideo(_ intent: VideoSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingVideo(intent) == true, permitted() else { return .notSubmitted }
        let control: [String: Any] = [
            "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
            "created_at": intent.delivery.createdAt, "account": account,
            "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient,
            "seconds": intent.video.seconds
        ]
        if let original = intent.video.original {
            guard !syncing, activeScopedSends == 0, diskFileSignal == nil,
                  original.staging.ready, let signal = try? FileTransferSignal() else { return .notSubmitted }
            let size = original.staging.expectedBytes
            return await runDiskTransfer(owner: owner, signal: signal, operation: intent.delivery.operation,
                                         recipient: intent.confirmedRecipient, size: size) {
                try await owner.sendDiskFile([
                    "video": control, "name": original.staging.name, "byte_count": size, "sha256": original.sha256
                ], staging: original.staging, signal: signal, video: intent.video)
            }
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call(control, binary: .video(intent.video))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func downloadVoice(_ key: MessageKey, reservation: UInt64? = nil, encoded: Bool = false,
                       permits: () -> Bool = { true }) async throws -> Data {
        guard permits() else { throw NativeIssue.unavailable }
        if reservation == nil {
            if !encoded, let cached = cachedMedia(key, kind: .voice), case .voice(let wave) = cached.copy { return wave }
            await yieldAutomaticMedia()
        }
        guard permits(), !Task.isCancelled, phase == .connected, reservation == nil || (!syncing && activeScopedSends == 0),
              let owner = link, let inbox,
              let voice = inbox.voice(for: key), let packet = voice.protectedPacket else {
            throw NativeIssue.unavailable
        }
        let tracked = reservation == nil ? trackDownload(encoded ? .encodedVoice(key) : .media(.init(key: key, kind: .voice))) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        var control: [String: Any] = ["media": pictureLookup(key, packet: packet)]
        if let reservation { control["reservation"] = reservation }
        if encoded { control["encoded"] = true }
        let data = try await owner.fetchMedia(control, kind: encoded ? .encodedVoice : .voice)
        guard permits(), current(owner, request), phase == .connected, self.inbox === inbox,
              inbox.voice(for: key) == voice, !Task.isCancelled,
              (encoded ? VoiceWave.acceptsEncoded(data) : VoiceWave.accepts(data)) else { throw NativeIssue.unavailable }
        if reservation == nil && !encoded { clearAutomaticIssue(key, kind: .voice) }
        verifiedForTasks = true
        return data
    }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        await submitVoice(intent, permitted: { intent.delivery.mcpVoicePart == nil })
    }

    func submitReviewedVoice(_ intent: VoiceSubmission, scope: UUID, store: DemoStore, operation: String,
                             recipient: String, prepared: MCPPreparedVoice, permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitVoice(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permitted() &&
                store.ownsMCPVoice(intent, operation: operation, to: recipient, prepared: prepared)
        })
    }

    private func submitVoice(_ intent: VoiceSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingVoice(intent) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call([
                "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt, "account": account,
                "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient
            ], binary: .voice(intent.voice))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func downloadSticker(_ key: MessageKey, reservation: UInt64? = nil, quoted: Bool = false,
                         permits: () -> Bool = { true }) async throws -> Data {
        guard permits() else { throw NativeIssue.unavailable }
        func source(_ store: DemoStore) -> AttachedSticker? {
            quoted ? store.quotedMedia(for: key)?.sticker : store.sticker(for: key)
        }
        if reservation == nil {
            if !quoted, let cached = cachedMedia(key, kind: .sticker), case .sticker(let bytes) = cached.copy { return bytes }
            await yieldAutomaticMedia()
        }
        guard permits(), !Task.isCancelled, phase == .connected, reservation == nil || (!syncing && activeScopedSends == 0),
              let owner = link, let inbox,
              let sticker = source(inbox), let packet = sticker.protectedPacket,
              let digest = sticker.digest else { throw NativeIssue.unavailable }
        let tracked = reservation == nil ? trackDownload(.attachment(key, kind: .sticker, quoted: quoted)) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        var control: [String: Any] = ["media": pictureLookup(key, packet: packet)]
        if let reservation { control["reservation"] = reservation }
        let data = try await owner.fetchMedia(control, kind: .sticker)
        guard permits(), current(owner, request), phase == .connected, self.inbox === inbox,
              source(inbox) == sticker, !Task.isCancelled, AttachedSticker.identity(data) == digest
        else { throw NativeIssue.unavailable }
        if reservation == nil && !quoted { clearAutomaticIssue(key, kind: .sticker) }
        verifiedForTasks = true
        return data
    }

    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome {
        await submitSticker(intent, permitted: { intent.delivery.mcpStickerDigest == nil })
    }

    func submitMCPSticker(_ intent: StickerSubmission, scope: UUID, store: DemoStore, operation: String,
                          recipient: String, digest: String, permits: () -> Bool) async -> TextSubmissionOutcome {
        await submitSticker(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && permits() &&
                store.ownsMCPSticker(intent, operation: operation, to: recipient, digest: digest)
        })
    }

    private func submitSticker(_ intent: StickerSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.phase == .submitting, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call([
                "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt, "account": account,
                "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient
            ], binary: .sticker(intent.sticker))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome {
        await submitLink(intent, permitted: { true })
    }

    #if os(iOS)
    func submitReviewedLink(_ intent: LinkSubmission, scope: UUID, store: DemoStore,
                            permits: () -> Bool) async -> TextSubmissionOutcome {
        await submitLink(intent, permitted: {
            self.summaryDeliveryScope(store: store) == scope && intent.delivery.mcpShareFingerprint != nil && permits()
        })
    }
    #endif

    private func submitLink(_ intent: LinkSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link, !syncing,
              intent.card.canSend, let title = intent.card.title, let url = intent.card.url,
              inbox?.ownsPendingLink(intent) == true,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true,
              permitted() else { return .notSubmitted }
        var card: [String: Any] = ["title": title, "url": url]
        if let summary = intent.card.summary { card["summary"] = summary }
        if let thumbnail = intent.card.thumbnailURL { card["thumbnail_url"] = thumbnail }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let result = try await owner.call([
                "action": "send_share", "operation": intent.delivery.operation,
                "client_id": intent.delivery.clientID, "created_at": intent.delivery.createdAt,
                "account": account, "recipient": intent.delivery.recipient,
                "confirmed_recipient": intent.confirmedRecipient, "card": card
            ])
            switch result.kind {
            case "accepted": return result.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    private func stickerJournal() throws -> StickerLibraryJournal {
        if let libraryJournal { return libraryJournal }
        let inboxFile = try DiskInbox.appSupport(for: account)
        let path = inboxFile.url.deletingPathExtension().appendingPathExtension("stickers-journal.json")
        let journal = try StickerLibraryJournal(account: account, disk: DiskInbox(url: path))
        libraryJournal = journal
        return journal
    }

    func stickerLibrary(_ query: [String: Any], permitted: () -> Bool = { true }) async throws -> StickerLibraryResult {
        guard phase == .connected, let owner = link, permitted() else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call(["action": "sticker_library", "query": query])
        guard current(owner, request), phase == .connected, !Task.isCancelled, permitted(),
              reply.kind == "library", let record = reply.library, record.isValid else { throw NativeIssue.unavailable }
        // The Rust reply only exposes complete Saved and Added snapshots.
        if !libraryMutationRunning { try? stickerJournal().reconcile(record) }
        return record
    }

    func librarySticker(id: String, pack: String? = nil, permitted: () -> Bool = { true }) async throws -> Data {
        guard phase == .connected, let owner = link, AttachedSticker.validDigest(id), permitted() else { throw NativeIssue.unavailable }
        let request = lease
        var query: [String: Any] = ["id":id]
        if let pack { query["pack"] = pack }
        let bytes = try await owner.fetchMedia(query, kind: .librarySticker)
        guard current(owner, request), phase == .connected, !Task.isCancelled, permitted(),
              AttachedSticker.identity(bytes) == id else { throw NativeIssue.unavailable }
        return bytes
    }

    func changeStickerLibrary(_ edit: StickerLibraryEdit, original: MessageKey? = nil) async -> StickerLibraryOutcome {
        await submitStickerLibraryEdit(edit, original: original, expected: nil, reviewed: nil, permitted: { true }).0
    }

    func reviewedStickerReceipt(_ operation: String, store: DemoStore) throws -> StickerLibraryJournal.Reviewed? {
        guard shortcutDraftScope(store: store) != nil else { throw NativeIssue.unavailable }
        return try stickerJournal().reviewedReceipt(operation)
    }

    func changeStickerLibraryForMCP(_ proposal: LocalMCPSavedEdit, prepared: OutgoingSticker? = nil, store: DemoStore, scope: UUID,
                                    permitted: () -> Bool) async -> (StickerLibraryOutcome, StickerLibraryResult?) {
        guard summaryDeliveryScope(store: store) == scope else { return (.notSubmitted, nil) }
        if proposal.preparation != nil {
            guard let prepared, proposal.edit == .save(prepared.id), proposal.original == nil,
                  proposal.expected == nil else { return (.notSubmitted, nil) }
            return await submitPreparedSticker(prepared, reviewed: proposal.operation, permitted: permitted)
        }
        guard prepared == nil else { return (.notSubmitted, nil) }
        switch proposal.edit {
        case .save:
            guard proposal.original != nil, proposal.expected == nil else { return (.notSubmitted, nil) }
        case .move, .remove:
            guard proposal.original == nil, let expected = proposal.expected, StickerLibraryResult.validSaved(expected),
                  expected.contains(proposal.edit.id) else { return (.notSubmitted, nil) }
        default: return (.notSubmitted, nil)
        }
        return await submitStickerLibraryEdit(proposal.edit, original: proposal.original, expected: proposal.expected,
                                              reviewed: proposal.operation, permitted: permitted)
    }

    private func submitStickerLibraryEdit(_ edit: StickerLibraryEdit, original: MessageKey?, expected: [String]?,
                                          reviewed: String?, permitted: () -> Bool) async
        -> (StickerLibraryOutcome, StickerLibraryResult?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              edit.isValid, permitted() else { return (.notSubmitted, nil) }
        let request = lease
        var query: [String: Any]
        switch edit {
        case .save(let id):
            guard let original, let item = inbox?.sticker(for: original), item.digest == id,
                  let packet = item.protectedPacket else { return (.notSubmitted, nil) }
            query = ["command":"save_received", "id":id, "thread":original.threadID,
                     "server_id":original.serverOrLocalID, "packet":packet.base64EncodedString()]
        case .remove(let id):
            query = ["command":"remove_saved", "id":id]
        case .move(let id, let anchor):
            query = ["command":"move_saved", "id":id]
            if let anchor { query["anchor"] = anchor }
        case .pack(let id, let added):
            query = ["command":"set_pack", "pack":id, "added":added]
        case .archive:
            return (.notSubmitted, nil)
        }
        if let expected { query["expected_order"] = expected }
        guard let journal = try? stickerJournal(), permitted() else { return (.notSubmitted, nil) }
        if let reviewed, let existing = journal.reviewedReceipt(reviewed) {
            return (existing.edit == edit ? existing.outcome : .notSubmitted, nil)
        }
        if journal.hasPending(edit) { return (.needsReview, nil) }
        guard let record = try? journal.begin(edit, reviewedOperation: reviewed) else { return (.notSubmitted, nil) }
        query["operation"] = record.operation
        libraryMutationRunning = true
        activeScopedSends += 1
        defer {
            libraryMutationRunning = false
            activeScopedSends -= 1
        }
        do {
            let reply = try await owner.call(["action":"sticker_library", "query":query])
            guard current(owner, request), phase == .connected, reply.kind == "library",
                  let result = reply.library, result.isValid, let outcome = result.mutation else { return (.needsReview, nil) }
            if outcome == .accepted && !edit.verified(by: result) { return (.needsReview, nil) }
            try journal.finish(record, with: outcome, result: result)
            return (outcome, result)
        } catch { return (.needsReview, nil) }
    }

    func savePreparedSticker(_ sticker: OutgoingSticker) async -> StickerLibraryOutcome {
        await submitPreparedSticker(sticker, reviewed: nil, permitted: { true }).0
    }

    private func submitPreparedSticker(_ sticker: OutgoingSticker, reviewed: String?, permitted: () -> Bool) async
        -> (StickerLibraryOutcome, StickerLibraryResult?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              permitted(), let journal = try? stickerJournal() else { return (.notSubmitted, nil) }
        let request = lease
        let edit = StickerLibraryEdit.save(sticker.id)
        if let reviewed, let existing = journal.reviewedReceipt(reviewed) {
            return (existing.edit == edit ? existing.outcome : .notSubmitted, nil)
        }
        if journal.hasPending(edit) { return (.needsReview, nil) }
        guard permitted(), let record = try? journal.begin(edit, reviewedOperation: reviewed)
        else { return (.notSubmitted, nil) }
        libraryMutationRunning = true
        activeScopedSends += 1
        defer {
            libraryMutationRunning = false
            activeScopedSends -= 1
        }
        do {
            let reply = try await owner.call(["operation": record.operation, "id": sticker.id],
                                             binary: .savePreparedSticker(sticker))
            guard current(owner, request), phase == .connected, reply.kind == "library",
                  let result = reply.library, result.isValid, let outcome = result.mutation else { return (.needsReview, nil) }
            if outcome == .accepted && !edit.verified(by: result) { return (.needsReview, nil) }
            try journal.finish(record, with: outcome, result: result)
            return (outcome, result)
        } catch { return (.needsReview, nil) }
    }

    func cachedStickerPack(_ pack: String) async -> StickerPackBundle? {
        guard phase == .connected, let owner = link, let cache = try? StickerPackCache.appCache(account: account) else { return nil }
        let request = lease
        let loaded = try? await Task.detached { try cache.load(pack) }.value
        guard current(owner, request), phase == .connected, !Task.isCancelled, let loaded else { return nil }
        if !libraryMutationRunning, let entry = try? stickerJournal().confirmedArchive(loaded) {
            await releaseStickerPack(entry, pack: pack, owner: owner, lease: request)
        }
        guard current(owner, request), phase == .connected else { return nil }
        return loaded
    }

    func removeCachedStickerPack(_ pack: String) async -> Bool {
        guard phase == .connected, let owner = link, !libraryMutationRunning,
              let cache = try? StickerPackCache.appCache(account: account) else { return false }
        let request = lease
        libraryMutationRunning = true
        defer { libraryMutationRunning = false }
        do {
            try await Task.detached { try cache.remove(pack) }.value
            return current(owner, request)
        } catch { return false }
    }

    func exportStickerPack(_ pack: String, name: String, operation: String) async throws -> StickerPackExport {
        guard phase == .connected, appInForeground, let owner = link, !Task.isCancelled,
              StickerLibraryEdit.validArchivePack(pack), TextDelivery.protocolID(for: operation) != 0,
              let cache = try? StickerPackCache.appCache(account: account) else { throw NativeIssue.unavailable }
        let request = lease, foreground = receptionGeneration
        guard foreground != 0, receiving(owner, request, foreground) else { throw NativeIssue.unavailable }
        let signal = try FileTransferSignal()
        let worker = Task.detached(priority: .utility) {
            guard let cached = try cache.load(pack), cached.operation == operation else { throw StickerPackCacheError.damaged }
            return try cached.export(name: name, signal: signal.pointer)
        }
        let output = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            signal.cancel()
            worker.cancel()
        }
        guard receiving(owner, request, foreground), output.ready else { throw NativeIssue.unavailable }
        return output
    }

    func downloadStickerPack(_ pack: String) async -> (StickerPackDownloadStatus, StickerPackBundle?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              StickerLibraryEdit.validArchivePack(pack), let journal = try? stickerJournal(),
              let cache = try? StickerPackCache.appCache(account: account) else { return (.notSubmitted, nil) }
        let request = lease
        let pending = journal.pendingArchive(pack)
        let edit = StickerLibraryEdit.archive(pack)
        if pending == nil && journal.hasPending(edit) { return (.needsReview, nil) }
        guard let entry = pending ?? (try? journal.begin(edit)) else { return (.notSubmitted, nil) }
        let tracked = trackDownload(.stickerPack(pack))
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        libraryMutationRunning = true
        activeScopedSends += 1
        defer { libraryMutationRunning = false; activeScopedSends -= 1 }
        do {
            let wire = try await owner.fetchMedia(["pack": pack, "operation": entry.operation,
                                                   "resume": pending != nil], kind: .packArchive)
            let account = account
            let bundle = try await Task.detached { try StickerPackBundle.parse(wire, account: account, pack: pack) }.value
            guard current(owner, request), phase == .connected, !Task.isCancelled else { return (.needsReview, nil) }
            guard bundle.operation == entry.operation else { return (.needsReview, nil) }
            switch bundle.status {
            case .ready:
                do { try await Task.detached { try cache.install(bundle) }.value }
                catch { return (.resumeAvailable, nil) }
                guard current(owner, request), phase == .connected else { return (.needsReview, nil) }
                guard try journal.confirmedArchive(bundle) == entry else { return (.needsReview, nil) }
                await releaseStickerPack(entry, pack: pack, owner: owner, lease: request)
                guard current(owner, request), phase == .connected else { return (.needsReview, nil) }
                verifiedForTasks = true
                return (.ready, bundle)
            case .notSubmitted, .rejected:
                // A resumed operation already crossed the acquisition boundary.
                if pending == nil { try journal.finish(entry, with: bundle.status == .rejected ? .rejected : .notSubmitted) }
                return (pending == nil ? bundle.status : .needsReview, nil)
            case .resumeAvailable, .needsReview: return (bundle.status, nil)
            }
        } catch { return (.needsReview, nil) }
    }

    private func releaseStickerPack(_ entry: StickerLibraryJournal.Record, pack: String, owner: NativeLink, lease request: UUID) async {
        guard current(owner, request) else { return }
        _ = try? await owner.call(["action":"sticker_library",
                                   "query":["command":"finish_archive","pack":pack,"operation":entry.operation]])
    }

    func close() {
        #if os(iOS)
        cancelAutomaticForegroundRestore()
        #endif
        retire(as: .idle)
    }

    private func current(_ owner: NativeLink, _ request: UUID) -> Bool {
        #if os(iOS)
        guard parkedSessionLease == nil else { return false }
        #endif
        return link === owner && lease == request
    }

    private func retire(as next: NativeConnectionPhase) {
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
        stopForegroundReception()
        lease = UUID()
        ownNickname = nil
        displayedNamePeers.removeAll()
        #if os(iOS)
        foregroundChatSoundPacer = .init()
        #endif
        forgetFriendDiscovery()
        forgetRemarkSelection()
        forgetPrivacySelection()
        forgetRemovalSelection()
        forgetGroupManagementSelection()
        forgetThreadPreferenceSelection()
        qr = nil
        pairingWindow = nil
        pairingStartedOnPhone = false
        pairingLAN = nil
        pairingLANStatus = nil
        inbox?.clearAttachmentDrafts()
        inbox?.clearVoiceRetryAudio()
        inbox = nil
        vaultBusy = false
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
            self.phase = next
            #if os(iOS)
            self.startAutomaticForegroundRestoreIfReady()
            #endif
        }
    }

    private func issue(_ code: String?) -> String {
        switch code {
        case "approval_required": String(localized: "需要重新授权")
        case "account_mismatch": String(localized: "账号与授权范围不符")
        case "transport_unavailable": String(localized: "无法连接授权服务")
        case "unsupported_confirmation": String(localized: "微信需要局域网确认；启用后请重新扫码")
        case "not_approved": String(localized: "微信尚未确认本次授权，请重新扫码并在微信中确认")
        case "login_service_error": String(localized: "微信返回了授权错误，未打开收件箱。")
        case "login_route_unapproved": String(localized: "授权接入地址尚未获准，未发送登录请求到该地址。")
        case "login_region_unapproved": String(localized: "微信要求换到另一个地区的接入地址，本机没有批准该地址。")
        case "login_challenge_invalid": String(localized: "本次扫码授权已失效，未打开收件箱。")
        case "login_exchange_unverified": String(localized: "未能核验最后的登录响应，未打开收件箱。")
        case "rejected": String(localized: "微信未完成本次授权，请重新扫码")
        case "lan_configuration": String(localized: "Wi-Fi 地址变更或不可用，请重新核对扫码设备地址")
        case "lan_confirmation_failed": String(localized: "局域网确认未完成，请核对 Wi-Fi 和扫码设备地址后重新扫码")
        case "expired": String(localized: "授权已过期")
        case "qr_refresh_failed": String(localized: "未能换码，请重新发起扫码授权")
        case "vault_missing": String(localized: "本机没有可恢复的授权，请扫码")
        case "vault_invalid": isPhoneDirectSetup ? String(localized: "本机授权已失效，请重新扫码") :
            String(localized: "本机授权记录无效，请删除记录后重新扫码")
        case "vault_unavailable": String(localized: "无法访问本机钥匙串。请解锁设备并确认已设置锁屏密码")
        default: String(localized: "授权连接未完成")
        }
    }
}
