import CryptoKit
import Foundation

/// Transport-independent format. Nothing in the envelope names the media type,
/// filename, sender account or recipient account. The service only handles a file.
enum PrivateMessageCodec {
    static let suffix = ".xmepriv"
    static let maxEnvelope = 16 * 1024 * 1024
    static let maxPayload = 15 * 1024 * 1024
    static let chunk = 256 * 1024
    private static let magic = Data([0x58, 0x4d, 0x45, 0x50, 1])
    enum Invalid: Error { case malformed, wrongPair, tooLarge }
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case text, picture, video, voice, sticker, file
        var id: Self { self }
        var title: String {
            switch self {
            case .text: "文字"
            case .picture: "图片"
            case .video: "视频"
            case .voice: "语音"
            case .sticker: "表情"
            case .file: "文件"
            }
        }
    }
    struct Content: Sendable {
        let kind: Kind
        let name: String
        let bytes: Data
    }
    private struct Metadata: Codable { let kind: Kind; let name: String }
    struct Card: Codable, Equatable, Sendable {
        let version: Int
        let account: String
        let peer: String
        let publicKey: Data

        var serialized: String? {
            guard let bytes = try? PrivateMessageCodec.encode(self) else { return nil }
            return "XME1:" + bytes.base64EncodedString()
        }

        static func parse(_ string: String, from peer: String, to account: String) throws -> Self {
            let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= 2048, value.hasPrefix("XME1:"),
                  let data = Data(base64Encoded: String(value.dropFirst(5))),
                  let card = try? JSONDecoder().decode(Self.self, from: data),
                  card.version == 1, card.account == peer, card.peer == account, peer != account,
                  card.publicKey.count == 33,
                  (try? P256.KeyAgreement.PublicKey(compressedRepresentation: card.publicKey)) != nil
            else { throw Invalid.wrongPair }
            return card
        }
    }

    struct Pair {
        let local: Card
        let remote: Card
        let digest: Data
        let isFirst: Bool
        var fingerprint: String {
            let hex = digest.prefix(16).map { String(format: "%02X", $0) }
            return stride(from: 0, to: hex.count, by: 2).map { hex[$0] + hex[$0 + 1] }.joined(separator: " ")
        }
        init(local: Card, remote: Card) throws {
            guard local.version == 1, remote.version == 1,
                  local.account == remote.peer, local.peer == remote.account,
                  local.account != remote.account, local.publicKey != remote.publicKey else { throw Invalid.wrongPair }
            self.local = local
            self.remote = remote
            isFirst = local.account.utf8.lexicographicallyPrecedes(remote.account.utf8)
            digest = Data(SHA256.hash(data: try PrivateMessageCodec.encode(isFirst ? [local, remote] : [remote, local])))
        }
    }

    private struct Header: Codable {
        let id: UUID
        let pair: Data
        let fromFirst: Bool
        let length: Int
        let remoteEncapsulation: Data
        let remoteKey: Data
        let ownEncapsulation: Data
        let ownKey: Data
    }

    static func filename(_ id: UUID) -> String { id.uuidString.lowercased() + suffix }
    static func id(for filename: String) -> UUID? {
        guard filename.utf8.count == 36 + suffix.utf8.count, filename.hasSuffix(suffix),
              let id = UUID(uuidString: String(filename.dropLast(suffix.count))), self.filename(id) == filename else { return nil }
        return id
    }
    /// Binds archived ciphertext to local attachment metadata without
    /// opening it. Direction and length distinguish unrelated file rows.
    struct AttachmentIdentity: Hashable, Sendable {
        let id: UUID
        let outgoing: Bool
        let bytes: Int

        init?(filename: String, outgoing: Bool, bytes: Int?) {
            guard let id = PrivateMessageCodec.id(for: filename),
                  let bytes, (1...maxEnvelope).contains(bytes) else { return nil }
            self.id = id
            self.outgoing = outgoing
            self.bytes = bytes
        }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    private static func number(_ value: Int) -> Data {
        var n = UInt32(value).bigEndian
        return withUnsafeBytes(of: &n) { Data($0) }
    }
    private static func number(_ data: Data, at start: Int) -> Int {
        data[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
    }
    private static func info(_ pair: Pair, _ id: UUID, _ length: Int, _ fromFirst: Bool, own: Bool) -> Data {
        magic + pair.digest + Data(id.uuidString.utf8) + number(length) + Data([fromFirst ? 1 : 0, own ? 1 : 0])
    }
    private static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value != "." && value != ".." &&
        !value.contains("/") && !value.contains("\\") && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func seal<K: HPKEDiffieHellmanPrivateKey>(_ content: Content, id: UUID, pair: Pair, key: K) throws -> Data
        where K.PublicKey == P256.KeyAgreement.PublicKey {
        guard (1...maxPayload).contains(content.bytes.count), validName(content.name) else { throw Invalid.tooLarge }
        let metadata = try encode(Metadata(kind: content.kind, name: content.name))
        guard metadata.count <= 2048 else { throw Invalid.malformed }
        let plain = number(metadata.count) + metadata + content.bytes
        let remote = try P256.KeyAgreement.PublicKey(compressedRepresentation: pair.remote.publicKey)
        let own = try P256.KeyAgreement.PublicKey(compressedRepresentation: pair.local.publicKey)
        let contentKey = SymmetricKey(size: .bits256)
        let rawKey = contentKey.withUnsafeBytes { Data($0) }
        var recipient = try HPKE.Sender(recipientKey: remote, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: info(pair, id, plain.count, pair.isFirst, own: false), authenticatedBy: key)
        var sender = try HPKE.Sender(recipientKey: own, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: info(pair, id, plain.count, pair.isFirst, own: true), authenticatedBy: key)
        let header = try encode(Header(id: id, pair: pair.digest, fromFirst: pair.isFirst, length: plain.count,
            remoteEncapsulation: recipient.encapsulatedKey, remoteKey: try recipient.seal(rawKey),
            ownEncapsulation: sender.encapsulatedKey, ownKey: try sender.seal(rawKey)))
        let prefix = magic + number(header.count) + header
        let aad = Data(SHA256.hash(data: prefix))
        var envelope = prefix
        for (index, offset) in stride(from: 0, to: plain.count, by: chunk).enumerated() {
            try Task.checkCancellation()
            let part = plain[offset..<min(offset + chunk, plain.count)]
            guard let sealed = try AES.GCM.seal(part, using: contentKey, authenticating: aad + number(index)).combined
            else { throw Invalid.malformed }
            envelope.append(sealed)
        }
        guard envelope.count <= maxEnvelope else { throw Invalid.tooLarge }
        return envelope
    }

    private static func parse(_ data: Data, id: UUID) throws -> (Header, Int) {
        guard (10...maxEnvelope).contains(data.count), data.prefix(magic.count) == magic else { throw Invalid.malformed }
        let start = magic.count + 4, size = number(data, at: magic.count)
        guard (1...2048).contains(size), start + size <= data.count else { throw Invalid.malformed }
        let header = try JSONDecoder().decode(Header.self, from: data[start..<(start + size)])
        guard header.id == id, header.pair.count == 32, (6...(maxPayload + 2052)).contains(header.length),
              header.remoteEncapsulation.count == 65, header.ownEncapsulation.count == 65,
              header.remoteKey.count == 48, header.ownKey.count == 48,
              data.count == start + size + header.length + 28 * ((header.length + chunk - 1) / chunk)
        else { throw Invalid.malformed }
        return (header, start + size)
    }

    static func inspect(_ data: Data, id: UUID) throws -> Data { try parse(data, id: id).0.pair }

    static func open<K: HPKEDiffieHellmanPrivateKey>(_ data: Data, id: UUID, pair: Pair, key: K,
                                                    outgoing: Bool) throws -> Content
        where K.PublicKey == P256.KeyAgreement.PublicKey {
        let (header, body) = try parse(data, id: id)
        let own = header.fromFirst == pair.isFirst
        guard header.pair == pair.digest, own == outgoing else { throw Invalid.wrongPair }
        let sender = try P256.KeyAgreement.PublicKey(compressedRepresentation: own ? pair.local.publicKey : pair.remote.publicKey)
        var hpke = try HPKE.Recipient(privateKey: key, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: info(pair, id, header.length, header.fromFirst, own: own),
            encapsulatedKey: own ? header.ownEncapsulation : header.remoteEncapsulation, authenticatedBy: sender)
        let rawKey = try hpke.open(own ? header.ownKey : header.remoteKey)
        guard rawKey.count == 32 else { throw Invalid.malformed }
        let contentKey = SymmetricKey(data: rawKey)
        let aad = Data(SHA256.hash(data: data.prefix(body)))
        var plain = Data()
        var offset = body
        for (index, start) in stride(from: 0, to: header.length, by: chunk).enumerated() {
            try Task.checkCancellation()
            let size = min(chunk, header.length - start) + 28
            let sealed = try AES.GCM.SealedBox(combined: data[offset..<(offset + size)])
            plain.append(try AES.GCM.open(sealed, using: contentKey, authenticating: aad + number(index)))
            offset += size
        }
        guard plain.count == header.length, plain.count > 4 else { throw Invalid.malformed }
        let size = number(plain, at: 0)
        guard (1...2048).contains(size), size + 4 < plain.count,
              plain.count - 4 - size <= maxPayload else { throw Invalid.malformed }
        let metadata = try JSONDecoder().decode(Metadata.self, from: plain[4..<(4 + size)])
        let bytes = plain.suffix(from: 4 + size)
        guard validName(metadata.name), metadata.kind != .text || String(data: bytes, encoding: .utf8) != nil
        else { throw Invalid.malformed }
        return Content(kind: metadata.kind, name: metadata.name, bytes: Data(bytes))
    }
}
