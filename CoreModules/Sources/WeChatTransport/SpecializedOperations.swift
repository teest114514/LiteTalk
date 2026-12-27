import ChatCore
import CWeChatProtocol
import Foundation

private final class PreparedMomentsMedia: @unchecked Sendable {
    let pointer: OpaquePointer
    init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit { xm_moments_media_job_free(pointer) }
}

/// One already-decoded Mini Program, not a transport or a login credential.
/// Dropping a suspended sheet releases the package without contacting the service.
public final class RustMiniProgramPackage: @unchecked Sendable {
    fileprivate let pointer: OpaquePointer
    fileprivate init(_ pointer: OpaquePointer) { self.pointer = pointer }
    deinit {
        let address = UInt(bitPattern: pointer)
        DispatchQueue.global(qos: .utility).async {
            xm_miniprogram_package_free(OpaquePointer(bitPattern: address))
        }
    }
}

public final class RustTransferSignal: @unchecked Sendable {
    let pointer: OpaquePointer

    public init() throws {
        guard let value = xm_file_transfer_new() else { throw RustSession.OperationError.unavailable }
        pointer = value
    }
    public func cancel() { xm_file_transfer_cancel(pointer) }
    public var progress: UInt64 { xm_file_transfer_progress(pointer) }
    deinit { xm_file_transfer_free(pointer) }
}

/// Keep the staging owner alive for the complete synchronous Rust invocation.
public struct RustTransferFiles: @unchecked Sendable {
    let source: Int32
    let journal: Int32
    let owner: AnyObject
    public init(source: Int32, journal: Int32, retaining owner: AnyObject) {
        self.source = source
        self.journal = journal
        self.owner = owner
    }
}

extension RustSession {
    public enum OperationError: Error {
        case unavailable, sourceCannotOpen, stickerStatus(UInt8, [UInt8]), mediaStatus(String)
    }

    public enum DiskSubmission: Sendable { case file, picture(Data), video(Data, Data) }
    public enum StreamKind: Sendable { case file, video, originalPicture, channels, moments, favorite }
    public enum FetchKind: Sendable { case voice, sticker(traceBytes: Int), librarySticker(traceBytes: Int), packArchive }
    public enum CallPortKind: Sendable { case audio, video, conferenceVideo }

    public struct PushEvents: Sendable {
        public let state: ReceiveLinkState
        public let messagesPending: Bool
        public let contactsPending: Bool
        public let catchUpPending: Bool
        public let momentsPending: Bool
        public let favoritesPending: Bool
        public let openIMSyncPending: Bool
        public let openIMContactSequence: UInt32?
        public let typingPushesPending: Bool
        public let clawbotSyncPending: Bool
        public let clawbotContactPending: Bool
    }

    private func onSessionQueue<Value>(using selected: DispatchQueue? = nil, _ operation: @escaping @Sendable (OpaquePointer) throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            (selected ?? queue).async { [self] in
                continuation.resume(with: Result { try operation(handle) })
            }
        }
    }

    private static func decode<Response: Decodable>(_ reply: XMNativeReply, maximum: Int, as type: Response.Type) throws -> Response {
        defer { xm_session_reply_free(reply) }
        guard let bytes = reply.bytes, reply.len > 0, reply.len <= maximum else { throw SessionReplyError.invalidReply }
        return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: reply.len))
    }

    public func sendFromDisk<Response: Decodable>(_ input: Data, as type: Response.Type,
        kind: DiskSubmission, signal: RustTransferSignal,
        open: @escaping @Sendable () throws -> RustTransferFiles) async throws -> Response {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await onSessionQueue { handle in
                let files: RustTransferFiles
                do { files = try open() } catch { throw OperationError.sourceCannotOpen }
                let reply = withExtendedLifetime(files.owner) {
                    input.withUnsafeBytes { rawBuffer in
                        let raw = rawBuffer.bindMemory(to: UInt8.self)
                        switch kind {
                        case .video(let clip, let poster):
                            return clip.withUnsafeBytes { clipBuffer in
                                poster.withUnsafeBytes { posterBuffer in
                                    xm_session_send_original_video(handle, raw.baseAddress, raw.count,
                                        clipBuffer.bindMemory(to: UInt8.self).baseAddress, clipBuffer.count,
                                        posterBuffer.bindMemory(to: UInt8.self).baseAddress, posterBuffer.count,
                                        files.source, files.journal, signal.pointer)
                                }
                            }
                        case .picture(let display):
                            return display.withUnsafeBytes {
                                xm_session_send_original_picture(handle, raw.baseAddress, raw.count,
                                    $0.bindMemory(to: UInt8.self).baseAddress, $0.count,
                                    files.source, files.journal, signal.pointer)
                            }
                        case .file:
                            return xm_session_send_file_from_fd(handle, raw.baseAddress, raw.count,
                                                                files.source, files.journal, signal.pointer)
                        }
                    }
                }
                return try Self.decode(reply, maximum: 4096, as: Response.self)
            }
        } onCancel: { signal.cancel() }
    }

    public func uploadFavorite<Response: Decodable>(_ input: Data, as type: Response.Type,
                                                        sources: [FileHandle]) async throws -> Response {
        guard input.count <= 1 << 20, sources.count <= 60 else { throw OperationError.unavailable }
        let signal = try RustTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await onSessionQueue(using: mediaQueue) { handle in
                let descriptors = sources.map(\.fileDescriptor)
                let reply = withExtendedLifetime(sources) {
                    input.withUnsafeBytes { bytes in
                        descriptors.withUnsafeBufferPointer { files in
                            xm_session_favorite_upload(handle, bytes.bindMemory(to: UInt8.self).baseAddress,
                                bytes.count, files.baseAddress, files.count, signal.pointer)
                        }
                    }
                }
                return try Self.decode(reply, maximum: 4096, as: Response.self)
            }
        } onCancel: { signal.cancel() }
    }

    public func stream<Response: Decodable>(_ input: Data, as type: Response.Type, descriptor: Int32,
        retaining owner: any Sendable, kind: StreamKind, signal: RustTransferSignal? = nil) async throws -> Response {
        let signal = try signal ?? RustTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if case .moments = kind {
                // Source admission is ordered with account requests. Only the
                // frozen, one-shot download runs on the independent media queue.
                let admission: (PreparedMomentsMedia?, Data?) = try await onSessionQueue { handle in
                    var failure = XMNativeReply(bytes: nil, len: 0)
                    let pointer = input.withUnsafeBytes { buffer in
                        let raw = buffer.bindMemory(to: UInt8.self)
                        return xm_session_prepare_moments_media(handle, raw.baseAddress, raw.count, &failure)
                    }
                    defer { xm_session_reply_free(failure) }
                    if let pointer { return (PreparedMomentsMedia(pointer), nil) }
                    guard let bytes = failure.bytes, (1...4096).contains(failure.len) else { throw SessionReplyError.invalidReply }
                    return (nil, Data(bytes: bytes, count: failure.len))
                }
                if let failure = admission.1 { return try JSONDecoder().decode(type, from: failure) }
                guard let prepared = admission.0 else { throw SessionReplyError.invalidReply }
                try Task.checkCancellation()
                let data: Data = try await onSessionQueue(using: momentsQueue) { _ in
                    let reply = withExtendedLifetime((owner, prepared)) {
                        xm_moments_media_job_into(prepared.pointer, descriptor, signal.pointer)
                    }
                    defer { xm_session_reply_free(reply) }
                    guard let bytes = reply.bytes, (1...4096).contains(reply.len) else { throw SessionReplyError.invalidReply }
                    return Data(bytes: bytes, count: reply.len)
                }
                return try JSONDecoder().decode(type, from: data)
            }
            let selected: DispatchQueue = switch kind {
            case .moments: momentsQueue
            default: mediaQueue
            }
            return try await onSessionQueue(using: selected) { handle in
                let reply = withExtendedLifetime(owner) {
                    input.withUnsafeBytes { buffer in
                        let raw = buffer.bindMemory(to: UInt8.self)
                        switch kind {
                        case .moments:
                            return xm_session_fetch_moments_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        case .channels:
                            return xm_session_fetch_channels_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        case .video:
                            return xm_session_fetch_video_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        case .originalPicture:
                            return xm_session_fetch_original_picture_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        case .favorite:
                            return xm_session_fetch_favorite_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        case .file:
                            return xm_session_fetch_file_into(handle, raw.baseAddress, raw.count, descriptor, signal.pointer)
                        }
                    }
                }
                return try Self.decode(reply, maximum: 4096, as: Response.self)
            }
        } onCancel: { signal.cancel() }
    }

    public func fetchMedia(_ input: Data, kind: FetchKind, maximum: Int, exactSize: UInt64?,
                           transfer supplied: RustTransferSignal? = nil) async throws -> Data {
        let signal: RustTransferSignal?
        switch kind {
        case .voice, .sticker: signal = try supplied ?? RustTransferSignal()
        case .librarySticker, .packArchive: signal = nil
        }
        return try await withTaskCancellationHandler {
            if signal != nil { try Task.checkCancellation() }
            return try await onSessionQueue(using: mediaQueue) { handle in
                var stickerStatus: UInt8 = 0
                var trace: [UInt8] = []
                let reply = input.withUnsafeBytes { buffer in
                    let raw = buffer.bindMemory(to: UInt8.self)
                    switch kind {
                    case .voice:
                        return xm_session_fetch_voice(handle, raw.baseAddress, raw.count, signal?.pointer)
                    case .sticker(let traceBytes):
                        trace = [UInt8](repeating: 0, count: min(max(traceBytes, 0), 16_384))
                        return trace.withUnsafeMutableBufferPointer {
                            xm_session_fetch_sticker(handle, raw.baseAddress, raw.count, signal?.pointer,
                                                     &stickerStatus, $0.baseAddress, $0.count)
                        }
                    case .librarySticker(let traceBytes):
                        trace = [UInt8](repeating: 0, count: min(max(traceBytes, 0), 16_384))
                        return trace.withUnsafeMutableBufferPointer {
                            xm_session_library_sticker(handle, raw.baseAddress, raw.count, &stickerStatus, $0.baseAddress, $0.count)
                        }
                    case .packArchive: return xm_session_download_sticker_pack(handle, raw.baseAddress, raw.count)
                    }
                }
                defer { xm_session_reply_free(reply) }
                if stickerStatus != 0 { throw OperationError.stickerStatus(stickerStatus, trace) }
                if case .voice = kind, let bytes = reply.bytes, (1...512).contains(reply.len), bytes.pointee == 123 {
                    struct Failure: Decodable { let kind: String; let error: String }
                    let decoded = try JSONDecoder().decode(Failure.self, from: Data(bytes: bytes, count: reply.len))
                    guard decoded.kind == "error" else { throw SessionReplyError.invalidReply }
                    throw OperationError.mediaStatus(decoded.error)
                }
                guard let bytes = reply.bytes, reply.len > 0, reply.len <= maximum,
                      exactSize.map({ UInt64(reply.len) == $0 }) ?? true else { throw SessionReplyError.invalidReply }
                return Data(bytes: bytes, count: reply.len)
            }
        } onCancel: { signal?.cancel() }
    }

    public func fetchPicturePreview<Response: Decodable>(_ input: Data, as type: Response.Type,
                                                            transfer: RustTransferSignal? = nil) async throws -> Response {
        let signal = try transfer ?? RustTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await onSessionQueue(using: mediaQueue) { handle in
                let reply = input.withUnsafeBytes {
                    let raw = $0.bindMemory(to: UInt8.self)
                    return xm_session_fetch_picture_preview(handle, raw.baseAddress, raw.count, signal.pointer)
                }
                return try Self.decode(reply, maximum: 2 * 1024 * 1024, as: Response.self)
            }
        } onCancel: { signal.cancel() }
    }

    public enum LocalEnrollment {
        case acceptDiscovered(String), forget
    }

    public func localEnrollment<Response: Decodable>(_ command: LocalEnrollment, as type: Response.Type) throws -> Response {
        let input: [String: String] = switch command {
        case .acceptDiscovered(let account): ["action": "accept_discovered", "account": account]
        case .forget: ["action": "forget"]
        }
        let request = try JSONEncoder().encode(input)
        let reply = request.withUnsafeBytes {
            let raw = $0.bindMemory(to: UInt8.self)
            return xm_session_call(handle, raw.baseAddress, raw.count)
        }
        return try Self.decode(reply, maximum: 24_576, as: type)
    }

    public func takeCallPort(_ id: String, generation: UInt64, kind: CallPortKind) async -> OpaquePointer? {
        let bytes = Array(id.utf8)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let port = bytes.withUnsafeBufferPointer {
                    switch kind {
                    case .audio: xm_session_take_call_audio(handle, generation, $0.baseAddress, $0.count)
                    case .video: xm_session_take_call_video(handle, generation, $0.baseAddress, $0.count)
                    case .conferenceVideo: xm_session_take_conference_video(handle, generation, $0.baseAddress, $0.count)
                    }
                }
                continuation.resume(returning: port)
            }
        }
    }

    public static func mediaPrefetchReservation(_ input: Data) -> UInt64 {
        input.withUnsafeBytes {
            let raw = $0.bindMemory(to: UInt8.self)
            return xm_media_prefetch_reservation(raw.baseAddress, raw.count)
        }
    }
    public static func originalPictureOffer(_ input: Data) -> UInt64 {
        input.withUnsafeBytes {
            let raw = $0.bindMemory(to: UInt8.self)
            return xm_original_picture_offer(raw.baseAddress, raw.count)
        }
    }

    public func takeMiniProgram(_ id: String) async -> RustMiniProgramPackage? {
        try? await onSessionQueue { handle -> RustMiniProgramPackage? in
            Array(id.utf8).withUnsafeBufferPointer {
                xm_session_take_miniprogram(handle, $0.baseAddress, $0.count).map(RustMiniProgramPackage.init)
            }
        }
    }

    public func restoreMiniProgram(_ package: RustMiniProgramPackage, generation: UInt64) async -> MiniProgramRebindResult {
        let code = try? await onSessionQueue { handle in
            withExtendedLifetime(package) { xm_session_restore_miniprogram(handle, generation, package.pointer) }
        }
        switch code {
        case 1: return .attached
        case 2: return .rejected
        default: return .interrupted
        }
    }

    public func revoke() { xm_session_cancel(handle) }
    public func setPushForeground(_ foreground: Bool) -> UInt64 { xm_session_push_foreground(handle, foreground ? 1 : 0) }
    public func enterPassivePush(_ generation: UInt64, allowReconnect: Bool = false) -> Bool {
        generation != 0 && xm_session_enter_passive_push_ex(handle, generation, allowReconnect ? 1 : 0) == 1
    }
    public func resumePassivePush(_ generation: UInt64) -> Bool {
        generation != 0 && xm_session_resume_passive_push(handle, generation) == 1
    }
    public func setPushNetworkPath(_ available: Bool?, generation: UInt64) {
        guard generation != 0 else { return }
        let path: UInt8 = available.map { $0 ? 1 : 2 } ?? 0
        _ = xm_session_set_push_network_path(handle, generation, path)
    }
    public func setPushWake(_ wake: ForegroundReceiveWake, generation: UInt64, enabled: Bool) -> Bool {
        let context = Unmanaged.passUnretained(wake).toOpaque()
        let callback: XMForegroundWake = { raw in
            guard let raw else { return }
            Unmanaged<ForegroundReceiveWake>.fromOpaque(raw).takeUnretainedValue().signalFromRust()
        }
        return xm_session_set_push_wake(handle, generation, enabled ? callback : nil, context) != 0
    }
    public func updatePushCursor(_ cursor: [UInt8], generation: UInt64) {
        _ = cursor.withUnsafeBufferPointer {
            xm_session_update_push_cursor(handle, generation, $0.baseAddress, $0.count)
        }
    }
    public func takePushEvents(generation: UInt64) -> PushEvents? {
        let bits = xm_session_take_push_events(handle, generation)
        guard bits & 0x80 != 0 else { return nil }
        let state: ReceiveLinkState = switch bits & 0x03 {
        case 1: .listening
        case 2: .reconnecting
        case 3: .polling
        default: .starting
        }
        return .init(state: state, messagesPending: bits & 0x04 != 0,
                     contactsPending: bits & 0x08 != 0, catchUpPending: bits & 0x10 != 0,
                     momentsPending: bits & 0x20 != 0, favoritesPending: bits & 0x40 != 0,
                     openIMSyncPending: bits & 0x100 != 0,
                     openIMContactSequence: bits & 0x200 != 0 ? UInt32(truncatingIfNeeded: bits >> 16) : nil,
                     typingPushesPending: bits & 0x400 != 0,
                     clawbotSyncPending: bits & 0x800 != 0,
                     clawbotContactPending: bits & 0x1000 != 0)
    }
    public func setSceneParked(_ parked: Bool) -> Bool { xm_session_set_scene_parked(handle, parked ? 1 : 0) == 1 }
    public func waitForSceneQueue() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
    public func suspendForCallPictureInPicture(_ id: String, generation: UInt64) -> Bool {
        Array(id.utf8).withUnsafeBufferPointer {
            xm_session_suspend_for_call_pip(handle, generation, $0.baseAddress, $0.count) == 1
        }
    }
    public func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                xm_session_drain_push(handle)
                continuation.resume()
            }
        }
    }

    public func publishMoment<Response: Decodable>(
        _ control: Data,
        media: [Data],
        as type: Response.Type,
        signal: RustTransferSignal? = nil
    ) async throws -> Response {
        let signal = try signal ?? RustTransferSignal()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await onSessionQueue(using: mediaQueue) { handle in
                let reply = Self.withPinnedMedia(media, index: 0, ptrs: [], lens: []) { ptrs, lens in
                    control.withUnsafeBytes { controlBuf in
                        let rawControl = controlBuf.bindMemory(to: UInt8.self)
                        if ptrs.isEmpty {
                            return xm_session_publish_moment(
                                handle,
                                rawControl.baseAddress,
                                rawControl.count,
                                nil,
                                nil,
                                0,
                                signal.pointer
                            )
                        }
                        return ptrs.withUnsafeBufferPointer { ptrBuf in
                            lens.withUnsafeBufferPointer { lenBuf in
                                xm_session_publish_moment(
                                    handle,
                                    rawControl.baseAddress,
                                    rawControl.count,
                                    ptrBuf.baseAddress,
                                    lenBuf.baseAddress,
                                    ptrs.count,
                                    signal.pointer
                                )
                            }
                        }
                    }
                }
                return try Self.decode(reply, maximum: 2 * 1024 * 1024, as: Response.self)
            }
        } onCancel: { signal.cancel() }
    }

    private static func withPinnedMedia<T>(
        _ media: [Data],
        index: Int,
        ptrs: [UnsafePointer<UInt8>?],
        lens: [Int],
        body: ([UnsafePointer<UInt8>?], [Int]) -> T
    ) -> T {
        guard index < media.count else {
            return body(ptrs, lens)
        }
        return media[index].withUnsafeBytes { raw in
            let typed = raw.bindMemory(to: UInt8.self)
            var nextPtrs = ptrs
            var nextLens = lens
            nextPtrs.append(typed.baseAddress)
            nextLens.append(typed.count)
            return withPinnedMedia(media, index: index + 1, ptrs: nextPtrs, lens: nextLens, body: body)
        }
    }
}
