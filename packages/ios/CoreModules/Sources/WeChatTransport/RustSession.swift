import CWeChatProtocol
import Foundation

public final class RustSession: @unchecked Sendable {
    private enum SessionError: Error { case invalidProfile }
    let handle: OpaquePointer
    let queue = DispatchQueue(label: "dev.agentwechat.xiaomei.native-session", qos: .userInitiated)
    let forwardedMediaQueue = DispatchQueue(label: "dev.agentwechat.xiaomei.forwarded-media", qos: .userInitiated, attributes: .concurrent)
    let mediaQueue = DispatchQueue(label: "dev.agentwechat.xiaomei.media-download", qos: .userInitiated, attributes: .concurrent)
    let momentsQueue = DispatchQueue(label: "dev.agentwechat.xiaomei.moments-media", qos: .utility, attributes: .concurrent)

    public init(profile: Data, installation: UUID? = nil, directVault: Data? = nil, discovery: Bool = false) throws {
        let raw = profile.withUnsafeBytes { profileBytes in
            let bytes = profileBytes.bindMemory(to: UInt8.self)
            guard var id = installation?.uuid else {
                return directVault == nil && !discovery ? xm_session_new(bytes.baseAddress, bytes.count) : nil
            }
            return withUnsafeBytes(of: &id) { value in
                let key = value.bindMemory(to: UInt8.self)
                if discovery {
                    return xm_session_new_for_direct_discovery(bytes.baseAddress, bytes.count, key.baseAddress, key.count)
                }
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
        guard let raw else { throw SessionError.invalidProfile }
        self.handle = raw
    }

    deinit {
        xm_session_cancel(handle)
        let address = UInt(bitPattern: handle)
        queue.async {
            xm_session_free(OpaquePointer(bitPattern: address))
        }
    }

    public enum BinarySubmission: Sendable {
        case picture(Data), file(Data), video(Data, Data), voice(Data), sticker(Data), savePreparedSticker(Data)
    }

    public enum SessionReplyError: Error { case invalidReply }

    public func call<Response: Decodable>(_ request: Data, binary: BinarySubmission? = nil,
                                          as type: Response.Type) async throws -> Response {
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let data = request.withUnsafeBytes {
                        let control = $0.bindMemory(to: UInt8.self)
                        switch binary {
                        case .picture(let picture):
                            return picture.withUnsafeBytes {
                                let jpeg = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_picture(handle, control.baseAddress, control.count,
                                                               jpeg.baseAddress, jpeg.count)
                            }
                        case .file(let attachment):
                            return attachment.withUnsafeBytes {
                                let bytes = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_file(handle, control.baseAddress, control.count,
                                                            bytes.baseAddress, bytes.count)
                            }
                        case .video(let video, let preview):
                            return video.withUnsafeBytes {
                                let movie = $0.bindMemory(to: UInt8.self)
                                return preview.withUnsafeBytes {
                                    let poster = $0.bindMemory(to: UInt8.self)
                                    return xm_session_send_video(handle, control.baseAddress, control.count,
                                        movie.baseAddress, movie.count, poster.baseAddress, poster.count)
                                }
                            }
                        case .voice(let voice):
                            return voice.withUnsafeBytes {
                                let audio = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_voice(handle, control.baseAddress, control.count,
                                                             audio.baseAddress, audio.count)
                            }
                        case .sticker(let sticker):
                            return sticker.withUnsafeBytes {
                                let gif = $0.bindMemory(to: UInt8.self)
                                return xm_session_send_sticker(handle, control.baseAddress, control.count,
                                                               gif.baseAddress, gif.count)
                            }
                        case .savePreparedSticker(let sticker):
                            return sticker.withUnsafeBytes {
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
                        throw SessionReplyError.invalidReply
                    }
                    let reply = try JSONDecoder().decode(Response.self, from: Data(bytes: bytes, count: data.len))
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func callForwarded<Response: Decodable>(_ request: Data, as type: Response.Type) async throws -> Response {
        return try await withCheckedThrowingContinuation { continuation in
            forwardedMediaQueue.async { [self] in
                do {
                    let data = request.withUnsafeBytes {
                        let control = $0.bindMemory(to: UInt8.self)
                        return xm_session_call_forwarded(handle, control.baseAddress, control.count)
                    }
                    defer { xm_session_reply_free(data) }
                    guard let bytes = data.bytes, data.len > 0, data.len <= 32 * 1024 * 1024 else {
                        throw SessionReplyError.invalidReply
                    }
                    let reply = try JSONDecoder().decode(Response.self, from: Data(bytes: bytes, count: data.len))
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

}
