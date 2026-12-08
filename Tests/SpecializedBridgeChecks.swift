import Foundation
import WeChatTransport

@main
private enum SpecializedBridgeChecks {
    private struct Reply: Decodable {
        let kind: String?
        let error: String?
    }

    static func main() async throws {
        // The bridge constructor only validates configuration. Use RFC 5737
        // documentation addresses; never start a connection or a login.
        let profile = Data(#"""
        {
          "account":"wxid_fixture_bridge","label":"XiaoeMei",
          "shortHost":"short.weixin.qq.com","longHost":"long.weixin.qq.com",
          "device":{"device_id":[97,97,97,97,97,97,97,97,97,97,97,97,97,97,97,97],
                    "device_type":"UnifiedPCLinux x86_64","client_version":-227271398},
          "endpoints":[{"host":"short.weixin.qq.com","address":"192.0.2.1:80"},
                       {"host":"long.weixin.qq.com","address":"192.0.2.2:80"}]
        }
        """#.utf8)
        let session = try RustSession(profile: profile)
        let malformed = Data("{}".utf8)
        let signal = try RustTransferSignal()
        precondition(signal.progress == 0)

        let reply = try await session.call(malformed, as: Reply.self)
        precondition(reply.error != nil, "invalid commands must stay rejected")
        precondition(session.takePushEvents(generation: UInt64.max) == nil)
        let audio = await session.takeCallPort("invalid", generation: UInt64.max, kind: .audio)
        precondition(audio == nil, "an unowned call must not return an audio port")

        do {
            _ = try await session.sendFromDisk(malformed, as: Reply.self, kind: .file, signal: signal) {
                throw CocoaError(.fileReadNoSuchFile)
            }
            preconditionFailure("opening a source must fail before invoking Rust")
        } catch RustSession.OperationError.sourceCannotOpen {}

        do {
            _ = try await session.fetchMedia(malformed, kind: .sticker(traceBytes: 256),
                                             maximum: 128, exactSize: nil)
            preconditionFailure("invalid sticker input must not return bytes")
        } catch RustSession.SessionReplyError.invalidReply {
        } catch RustSession.OperationError.stickerStatus(let status, let trace) {
            precondition(status != 0 && trace.count == 256)
        }
        precondition(RustSession.mediaPrefetchReservation(malformed) == 0)
        precondition(RustSession.originalPictureOffer(malformed) == 0)
        signal.cancel()
        session.revoke()
        await session.waitForSceneQueue()
        print("Specialized bridge checks passed: scoped FFI admission, source-open failure, and bounded sticker diagnostics.")
    }
}
