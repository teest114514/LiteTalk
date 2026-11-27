import CryptoKit
import Foundation

struct ForwardedText: Codable, Equatable, Sendable {
    let transcript: String
    let truncated: Bool

    var isValid: Bool { ForwardedRecord.safe(transcript, max: 64 * 1024) }
}

struct ForwardedRecord: Codable, Equatable, Sendable {
    static let packetLimit = 32 * 1024

    let title: String?
    let summary: String?
    var transcript: String?
    var truncated: Bool
    let locatorHash: String?
    var protectedPacket: Data?

    var text: ForwardedText? {
        transcript.map { .init(transcript: $0, truncated: truncated) }
    }

    var isValid: Bool {
        guard (title.map { Self.safe($0, max: 4096) } ?? true),
              (summary.map { Self.safe($0, max: 4096) } ?? true),
              (text?.isValid ?? true) else { return false }
        if let locatorHash {
            guard locatorHash.utf8.count == 64, locatorHash.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { return false }
            if let packet = protectedPacket {
                return transcript == nil && !truncated && !packet.isEmpty && packet.count <= Self.packetLimit &&
                    Self.hash(packet) == locatorHash
            }
            return transcript != nil
        }
        return protectedPacket == nil
    }

    func replacingStub(with verified: ForwardedText) -> Self? {
        guard isValid, protectedPacket != nil, verified.isValid else { return nil }
        var result = self
        result.transcript = verified.transcript
        result.truncated = verified.truncated
        result.protectedPacket = nil
        return result
    }

    func supersedes(_ stub: Self) -> Bool {
        protectedPacket == nil && text != nil &&
            locatorHash != nil && locatorHash == stub.locatorHash &&
            title == stub.title && summary == stub.summary &&
            stub.protectedPacket != nil && stub.isValid
    }

    func matches(_ query: String) -> Bool {
        [title, summary, transcript].compactMap { $0 }.contains { $0.localizedStandardContains(query) }
    }

    static func hash(_ packet: Data) -> String {
        SHA256.hash(data: packet).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate static func safe(_ value: String, max: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.utf8.count <= max && !value.unicodeScalars.contains { scalar in
            (scalar.properties.generalCategory == .control && scalar != "\t" && scalar != "\n") ||
                [0x061c, 0x200e, 0x200f].contains(scalar.value) ||
                (0x202a...0x202e).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
        }
    }
}
