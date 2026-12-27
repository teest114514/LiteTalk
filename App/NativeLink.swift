import ChatCore
import Foundation
import WeChatTransport

enum NativeIssue: Error {
    case invalidProfile, invalidReply, unavailable, sourceCannotOpen
}

typealias FileTransferSignal = RustTransferSignal

final class NativeLink: @unchecked Sendable {
    enum Submission {
        case picture(OutgoingPicture)
        case file(OutgoingFile)
        case video(OutgoingVideo)
        case voice(OutgoingVoice)
        case sticker(OutgoingSticker)
        case savePreparedSticker(OutgoingSticker)
    }

    private let session: RustSession

    init(profile: Data, installation: UUID? = nil, directVault: Data? = nil, discovery: Bool = false) throws {
        do {
            session = try .init(profile: profile, installation: installation, directVault: directVault, discovery: discovery)
        } catch { throw NativeIssue.invalidProfile }
    }

    #if os(iOS)
    func takeCallAudio(_ id: String, generation: UInt64) async -> CallAudioPort? {
        await session.takeCallPort(id, generation: generation, kind: .audio).map { CallAudioPort(owning: $0) }
    }

    func takeCallVideo(_ id: String, generation: UInt64) async -> CallVideoPort? {
        await session.takeCallPort(id, generation: generation, kind: .video).map { CallVideoPort(owning: $0) }
    }

    func takeConferenceVideo(_ id: String, generation: UInt64) async -> ConferenceVideoPort? {
        await session.takeCallPort(id, generation: generation, kind: .conferenceVideo).map { ConferenceVideoPort(owning: $0) }
    }
    #endif

    func openVideoStream(account: String, generation: UInt64, source: [String: Any]) async throws -> RustVideoStream {
        let control = try JSONSerialization.data(withJSONObject: [
            "account": account, "generation": generation, "source": source
        ] as [String: Any])
        return try await session.openVideoStream(control)
    }

    func call(_ object: [String: Any], binary: Submission? = nil) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        let payload: RustSession.BinarySubmission? = switch binary {
        case .picture(let picture): .picture(picture.jpeg)
        case .file(let file): .file(file.bytes)
        case .video(let video): .video(video.movie, video.poster)
        case .voice(let voice): .voice(voice.pcm)
        case .sticker(let sticker): .sticker(sticker.original)
        case .savePreparedSticker(let sticker): .savePreparedSticker(sticker.original)
        case nil: nil
        }
        do { return try await session.call(request, binary: payload, as: NativeReply.self) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    /// Used when the caller has already size-checked the exact serialized control.
    func callSerializedControl(_ request: Data) async throws -> NativeReply {
        do { return try await session.call(request, as: NativeReply.self) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    func callForwarded(_ object: [String: Any], maximum: Int = 32 * 1024 * 1024) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        do { return try await session.callForwarded(request, as: NativeReply.self, maximum: maximum) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    func publishMoment(_ object: [String: Any], media: [Data], signal: FileTransferSignal? = nil) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        do { return try await session.publishMoment(request, media: media, as: NativeReply.self, signal: signal) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
        catch RustSession.OperationError.unavailable { throw NativeIssue.unavailable }
    }


    func receive(_ command: ReceiveCommand) async throws -> NativeReply {
        do { return try await session.call(JSONEncoder().encode(command), as: NativeReply.self) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    enum FetchKind: Sendable {
        case voice, encodedVoice, sticker, librarySticker, packArchive
        var limit: Int {
            switch self {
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
        let kind: RustSession.DiskSubmission
        if let video { kind = .video(video.movie, video.poster) }
        else if let picture { kind = .picture(picture.jpeg) }
        else { kind = .file }
        do {
            return try await session.sendFromDisk(request, as: NativeReply.self, kind: kind, signal: signal) {
                let handles = try staging.openSendHandles()
                return .init(source: handles.source, journal: handles.journal, retaining: handles)
            }
        } catch RustSession.OperationError.sourceCannotOpen { throw NativeIssue.sourceCannotOpen }
          catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    func uploadFavorite(_ request: Data, sources: [FileHandle]) async throws -> NativeReply {
        try await session.uploadFavorite(request, as: NativeReply.self, sources: sources)
    }

    typealias StreamKind = RustSession.StreamKind

    func streamFile(_ object: [String: Any], into staging: AttachmentStaging,
                    kind: StreamKind = .file, signal: FileTransferSignal? = nil) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        do {
            return try await session.stream(request, as: NativeReply.self, descriptor: staging.descriptor,
                                            retaining: staging, kind: kind, signal: signal ?? AutomaticMediaDownlink.signal)
        } catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
          catch RustSession.OperationError.unavailable { throw NativeIssue.unavailable }
    }

    func fetchMedia(_ object: [String: Any], size: UInt64? = nil, kind: FetchKind) async throws -> Data {
        let request = try JSONSerialization.data(withJSONObject: object)
        let operation: RustSession.FetchKind = switch kind {
        case .voice, .encodedVoice: .voice
        case .sticker: .sticker(traceBytes: DownloadDiagnostic.Attempt.bufferBytes)
        case .librarySticker: .librarySticker(traceBytes: DownloadDiagnostic.Attempt.bufferBytes)
        case .packArchive: .packArchive
        }
        do {
            return try await session.fetchMedia(request, kind: operation, maximum: kind.limit, exactSize: size,
                                                transfer: AutomaticMediaDownlink.signal)
        } catch RustSession.OperationError.mediaStatus(let code) {
            throw DownloadDiagnostic.Failure.bridge(code)
        } catch RustSession.OperationError.stickerStatus(let code, let trace) {
            throw StickerReadFailure(issue: StickerDownloadIssue(rawValue: code) ?? .download,
                                     attempts: DownloadDiagnostic.Attempt.decode(trace))
        } catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
          catch RustSession.OperationError.unavailable { throw NativeIssue.unavailable }
    }

    func picturePreview(_ object: [String: Any]) async throws -> NativeReply {
        let request = try JSONSerialization.data(withJSONObject: object)
        do { return try await session.fetchPicturePreview(request, as: NativeReply.self,
                                                          transfer: AutomaticMediaDownlink.signal) }
        catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
        catch RustSession.OperationError.unavailable { throw NativeIssue.unavailable }
    }

    #if os(iOS)
    func acceptDiscovered(_ account: String) throws {
        do {
            let reply = try session.localEnrollment(.acceptDiscovered(account), as: NativeReply.self)
            guard reply.kind == "connected", reply.account == account else { throw NativeIssue.invalidReply }
        } catch RustSession.SessionReplyError.invalidReply { throw NativeIssue.invalidReply }
    }

    func forgetUnpublishedDiscovery() {
        _ = try? session.localEnrollment(.forget, as: NativeReply.self)
    }
    #endif

    func takePushEvents(generation: UInt64) -> ForegroundPushSnapshot? {
        session.takePushEvents(generation: generation).map {
            .init(state: $0.state, messagesPending: $0.messagesPending,
                  contactsPending: $0.contactsPending, catchUpPending: $0.catchUpPending,
                  momentsPending: $0.momentsPending, favoritesPending: $0.favoritesPending,
                  openIMSyncPending: $0.openIMSyncPending, openIMContactSequence: $0.openIMContactSequence,
                  typingPushesPending: $0.typingPushesPending,
                  clawbotSyncPending: $0.clawbotSyncPending,
                  clawbotContactPending: $0.clawbotContactPending)
        }
    }

    func takeMiniProgram(_ id: String) async -> RustMiniProgramPackage? {
        await session.takeMiniProgram(id)
    }

    func restoreMiniProgram(_ package: RustMiniProgramPackage, generation: UInt64) async -> MiniProgramRebindResult {
        await session.restoreMiniProgram(package, generation: generation)
    }

    func revoke() { session.revoke() }
    func setPushForeground(_ foreground: Bool) -> UInt64 { session.setPushForeground(foreground) }
    func enterPassivePush(_ generation: UInt64, allowReconnect: Bool = false) -> Bool {
        session.enterPassivePush(generation, allowReconnect: allowReconnect)
    }
    func resumePassivePush(_ generation: UInt64) -> Bool { session.resumePassivePush(generation) }
    func setPushNetworkPath(_ available: Bool?, generation: UInt64) {
        session.setPushNetworkPath(available, generation: generation)
    }
    func setPushWake(_ wake: ForegroundReceiveWake, generation: UInt64, enabled: Bool) -> Bool {
        session.setPushWake(wake, generation: generation, enabled: enabled)
    }
    func updatePushCursor(_ cursor: [UInt8], generation: UInt64) { session.updatePushCursor(cursor, generation: generation) }
    func setSceneParked(_ parked: Bool) -> Bool { session.setSceneParked(parked) }
    func waitForSceneQueue() async { await session.waitForSceneQueue() }
    func suspendForCallPictureInPicture(_ id: String, generation: UInt64) -> Bool {
        session.suspendForCallPictureInPicture(id, generation: generation)
    }
    func drain() async { await session.drain() }
}
