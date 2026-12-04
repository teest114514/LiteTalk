import CryptoKit
import Foundation

/// An ephemeral, explicit confirmation. Only a one-way fingerprint is retained
/// in the outbox so an ambiguous result cannot replay across sheet opens.
struct PlainForwardReview: Identifiable, Equatable {
    let id = UUID()
    let account: String
    let source: MessageKey
    let recipient: String
    let recipientTitle: String
    let text: String
    let deadline = ContinuousClock.now + .seconds(120)
    var operation: String { id.uuidString.lowercased() }
    var fingerprint: String {
        let fields = ["separate-text-v1", account, source.threadID, source.serverOrLocalID, recipient]
        let framed = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(framed.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct ForwardedItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let depth: UInt8
    let dataType: UInt32
    var senderName: String?
    var senderID: String?
    var senderAvatarURL: String?
    var timestampText: String?
    var timestampEpoch: UInt64?
    var title: String?
    var desc: String?
    var fileExt: String?
    var fileSize: UInt64?
    var linkURL: String?
    var hasMedia: Bool
    var hasThumb: Bool
    var nestedItems: [ForwardedItem]?
}

struct ForwardedText: Codable, Equatable, Sendable {
    let transcript: String
    let truncated: Bool
    var items: [ForwardedItem]? = nil
    var hasMedia: Bool? = nil
    var expandedXml: Data? = nil

    var isValid: Bool { ForwardedRecord.safe(transcript, max: 64 * 1024) }
}

struct ForwardedRecord: Codable, Equatable, Sendable {
    static let packetLimit = 32 * 1024

    let title: String?
    let summary: String?
    var transcript: String?
    var items: [ForwardedItem]? = nil
    var truncated: Bool
    var needsExpansion: Bool? = nil
    var hasMedia: Bool? = nil
    var expandedXml: Data? = nil
    let locatorHash: String?
    var protectedPacket: Data?

    var text: ForwardedText? {
        transcript.map {
            .init(
                transcript: $0,
                truncated: truncated,
                items: items,
                hasMedia: hasMedia,
                expandedXml: expandedXml
            )
        }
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
                let expansionOnly = needsExpansion ?? (transcript == nil)
                if expansionOnly {
                    return transcript == nil && !truncated && !packet.isEmpty &&
                        packet.count <= Self.packetLimit && Self.hash(packet) == locatorHash
                }
                return !packet.isEmpty && packet.count <= Self.packetLimit &&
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
        result.items = verified.items
        result.truncated = verified.truncated
        result.needsExpansion = false
        result.hasMedia = verified.hasMedia
        result.expandedXml = verified.expandedXml
        if verified.expandedXml != nil || verified.hasMedia != true {
            result.protectedPacket = nil
        }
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
