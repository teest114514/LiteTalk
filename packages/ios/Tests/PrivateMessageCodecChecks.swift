import CryptoKit
import Foundation

@main
enum PrivateMessageCodecChecks {
    static func reject(_ reason: String, _ operation: () throws -> Void) {
        do { try operation(); preconditionFailure("Accepted " + reason) } catch {}
    }

    static func checkRecallIdentity() throws {
        typealias Codec = PrivateMessageCodec
        let id = UUID()
        let file = Codec.filename(id)
        let saved = Codec.AttachmentIdentity(filename: file, outgoing: false, bytes: 512)!
        let marker = Codec.AttachmentIdentity(filename: file, outgoing: false, bytes: 512)!
        let recalled = [marker: Date()]
        precondition(recalled[saved] != nil)
        precondition(Codec.AttachmentIdentity(filename: file, outgoing: true, bytes: 512) != saved)
        precondition(Codec.AttachmentIdentity(filename: file, outgoing: false, bytes: 511) != saved)
        precondition(Codec.AttachmentIdentity(filename: file, outgoing: false, bytes: nil) == nil)
        precondition(Codec.AttachmentIdentity(filename: file, outgoing: false, bytes: Codec.maxEnvelope + 1) == nil)
        precondition(Codec.AttachmentIdentity(filename: "ordinary.pdf", outgoing: false, bytes: 512) == nil)
        print("Private recall identity matches saved ciphertext without opening it and rejects unrelated metadata.")
    }

    static func main() throws {
        try checkRecallIdentity()
        if CommandLine.arguments.contains("--recall-only") { return }
        typealias Codec = PrivateMessageCodec
        let alice = P256.KeyAgreement.PrivateKey(), bob = P256.KeyAgreement.PrivateKey()
        let outsider = P256.KeyAgreement.PrivateKey()
        let a = Codec.Card(version: 1, account: "alice", peer: "bob", publicKey: alice.publicKey.compressedRepresentation)
        let b = Codec.Card(version: 1, account: "bob", peer: "alice", publicKey: bob.publicKey.compressedRepresentation)
        let pairA = try Codec.Pair(local: a, remote: b), pairB = try Codec.Pair(local: b, remote: a)
        let readCard = try Codec.Card.parse(a.serialized!, from: "alice", to: "bob")
        precondition(readCard == a && pairA.fingerprint == pairB.fingerprint)
        reject("foreign card") { _ = try Codec.Card.parse(a.serialized!, from: "alice", to: "charlie") }
        reject("self pair") { _ = try Codec.Pair(local: a, remote: a) }
        for kind in Codec.Kind.allCases {
            let bytes = kind == .text ? Data("PRIV-HIDDEN-正文".utf8) : Data(repeating: 0x6E, count: Codec.chunk + 45)
            let name = "PRIV-HIDDEN-文件-" + kind.rawValue
            let content = Codec.Content(kind: kind, name: name, bytes: bytes)
            let id = UUID()
            let envelope = try Codec.seal(content, id: id, pair: pairA, key: alice)
            let received = try Codec.open(envelope, id: id, pair: pairB, key: bob, outgoing: false)
            let local = try Codec.open(envelope, id: id, pair: pairA, key: alice, outgoing: true)
            precondition(received.bytes == bytes && local.bytes == bytes && received.name == name && received.kind == kind)
            precondition(envelope.range(of: Data(name.utf8)) == nil)
            precondition(Codec.id(for: Codec.filename(id)) == id)
            let reverse = try Codec.seal(content, id: id, pair: pairB, key: bob)
            let response = try Codec.open(reverse, id: id, pair: pairA, key: alice, outgoing: false)
            precondition(response.bytes == bytes)
            reject("wrong key") { _ = try Codec.open(envelope, id: id, pair: pairB, key: outsider, outgoing: false) }
            reject("wrong direction") { _ = try Codec.open(envelope, id: id, pair: pairB, key: bob, outgoing: true) }
            reject("wrong ID") { _ = try Codec.open(envelope, id: UUID(), pair: pairB, key: bob, outgoing: false) }
            var corrupted = envelope
            corrupted[corrupted.count - 1] ^= 1
            reject("modified tag") { _ = try Codec.open(corrupted, id: id, pair: pairB, key: bob, outgoing: false) }
            reject("truncation") { _ = try Codec.open(envelope.dropLast(), id: id, pair: pairB, key: bob, outgoing: false) }
            corrupted = envelope
            corrupted[4] = 2
            reject("unknown version") { _ = try Codec.open(corrupted, id: id, pair: pairB, key: bob, outgoing: false) }
        }
        let bytes = Data(repeating: 72, count: Codec.maxPayload), id = UUID()
        let bounded = try Codec.seal(.init(kind: .file, name: "file.bin", bytes: bytes), id: id, pair: pairA, key: alice)
        let decoded = try Codec.open(bounded, id: id, pair: pairB, key: bob, outgoing: false)
        precondition(bounded.count <= Codec.maxEnvelope && bytes == decoded.bytes)
        reject("oversized payload") {
            _ = try Codec.seal(.init(kind: .file, name: "file.bin", bytes: bytes + Data([1])), id: UUID(), pair: pairA, key: alice)
        }
        print("Private envelope: six types, both directions, sender copy, key/ID/version/tamper/size rejection passed.")
    }
}
