import CryptoKit
import Foundation

private final class ArchiveJournalDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
@main
private enum StickerPackCacheChecks {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("test-pack-" + UUID().uuidString, isDirectory: true)
        let cache = StickerPackCache(root: root.appendingPathComponent("fixture"), account: "fixture")
        defer { try? FileManager.default.removeItem(at: root) }
        let journalDisk = ArchiveJournalDisk()
        let journal = try StickerLibraryJournal(account: "fixture", disk: journalDisk)
        let pack = "free.fixture"
        let entry = try journal.begin(.archive(pack))
        precondition(journal.hasPending(.pack(pack, added: false)))
        let original = try OutgoingSticker.builtin(0).original
        let preview = try OutgoingSticker.builtin(1).original
        let icon = Data([4, 5, 6])
        let wire = try packet(operation: entry.operation, original: original, preview: preview, icon: icon)
        let bundle = try StickerPackBundle.parse(wire, account: "fixture", pack: pack)
        precondition(bundle.entries.count == 1 && bundle.entries[0].caption == "测试表情")
        precondition(bundle.original(bundle.entries[0]) == original && bundle.thumbnail(bundle.entries[0]) == preview)
        precondition(bundle.iconBytes() == icon)
        precondition((try? StickerPackBundle.parse(wire, account: "different", pack: pack)) == nil)
        precondition((try? StickerPackBundle.parse(wire, account: "fixture", pack: "wrong")) == nil)
        precondition((try? StickerPackBundle.parse(wire, account: "fixture", pack: "../escape")) == nil)
        precondition((try? StickerPackBundle.parse(wire.dropLast(), account: "fixture", pack: pack)) == nil)
        var malformed = wire
        malformed[malformed.count - 1] ^= 0xff
        precondition((try? StickerPackBundle.parse(malformed, account: "fixture", pack: pack)) == nil)
        let wrongIdentity = try packet(operation: entry.operation, original: original, preview: preview, icon: icon,
                                       identity: String(repeating: "0", count: 32))
        precondition((try? StickerPackBundle.parse(wrongIdentity, account: "fixture", pack: pack)) == nil)

        let before = try cache.load(pack)
        precondition(before == nil)
        let older = try packet(operation: "550e8400-e29b-41d4-a716-446655440099", original: original, preview: preview, icon: icon)
        let stale = try StickerPackBundle.parse(older, account: "fixture", pack: pack)
        try cache.install(stale)
        let oldRecord = try journal.confirmedArchive(stale)
        precondition(oldRecord == nil && journal.pendingArchive(pack) == entry)
        try cache.install(bundle)
        let loaded = try cache.load(pack)!
        let reopened = try StickerLibraryJournal(account: "fixture", disk: journalDisk)
        precondition(loaded.status == .ready && reopened.pendingArchive(pack) == entry)
        let result = try reopened.confirmedArchive(loaded)
        precondition(result == entry && reopened.records.isEmpty)
        let remote = StickerPackCache(root: cache.root, account: "other")
        precondition((try? remote.load(pack)) == nil)
        let unrelated = cache.root.appendingPathComponent("unrelated.xmpack")
        try Data("keep".utf8).write(to: unrelated)
        try cache.remove(pack)
        let removed = try cache.load(pack)
        precondition(removed == nil && FileManager.default.fileExists(atPath: unrelated.path))
        try checkStorage(cache, bundle: bundle, wire: wire, journal: reopened, root: root,
                         original: original, preview: preview, icon: icon)
        let unrelatedData = try Data(contentsOf: unrelated)
        precondition(unrelatedData == Data("keep".utf8))
        print("Pack cache checks passed: storage accounting, scoped removal, pending journal and unrelated file preservation.")
    }

    private static func checkStorage(_ cache: StickerPackCache, bundle: StickerPackBundle, wire: Data,
                                     journal: StickerLibraryJournal, root: URL, original: Data, preview: Data, icon: Data) throws {
        let inbox = DiskInbox(url: root.appendingPathComponent("inbox.json"))
        let emptyInbox = try inbox.storedByteCount()
        precondition(emptyInbox == 0)
        let savedInbox = Data("{\"messages\":[\"keep\"]}".utf8)
        try inbox.save(savedInbox)
        let emptyUsage = try cache.usage(keeping: [])
        precondition(emptyUsage == .init(count: 0, bytes: 0, protectedCount: 0))

        try cache.install(bundle)
        let pendingPack = "free.pending"
        let entry = try journal.begin(.archive(pendingPack))
        let pendingWire = try packet(operation: entry.operation, original: original, preview: preview,
                                     icon: icon, pack: pendingPack)
        let pending = try StickerPackBundle.parse(pendingWire, account: cache.account, pack: pendingPack)
        try cache.install(pending)

        let sibling = root.appendingPathComponent("other-account", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: sibling, withIntermediateDirectories: true)
        let otherDigest = SHA256.hash(data: Data(bundle.pack.utf8)).map { String(format: "%02x", $0) }.joined()
        let otherFile = sibling.appendingPathComponent(otherDigest + ".xmpack")
        try wire.write(to: otherFile)
        let symlink = cache.root.appendingPathComponent(String(repeating: "a", count: 64) + ".xmpack")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: otherFile)
        let directory = cache.root.appendingPathComponent(String(repeating: "b", count: 64) + ".xmpack")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let linkedRoot = root.appendingPathComponent("linked")
        try manager.createSymbolicLink(at: linkedRoot, withDestinationURL: sibling)
        let linkedCache = StickerPackCache(root: linkedRoot, account: cache.account)
        precondition((try? linkedCache.clearDownloadedPacks(keeping: [])) == nil)

        let bytes = try inbox.storedByteCount()
        precondition(bytes == Int64(savedInbox.count))
        let usage = try cache.usage(keeping: [pendingPack])
        precondition(usage == .init(count: 2, bytes: Int64(wire.count + pendingWire.count), protectedCount: 1))
        let count = try cache.clearDownloadedPacks(keeping: [pendingPack])
        precondition(count == 1 && journal.pendingArchive(pendingPack) == entry)
        let remaining = try cache.usage(keeping: [pendingPack])
        precondition(remaining == .init(count: 1, bytes: Int64(pendingWire.count), protectedCount: 1))
        let removed = try cache.load(bundle.pack)
        let retained = try cache.load(pendingPack)
        precondition(removed == nil && retained?.operation == entry.operation)
        let afterInbox = try inbox.load()
        let other = try Data(contentsOf: otherFile)
        precondition(afterInbox == savedInbox && other == wire)
        precondition(manager.fileExists(atPath: symlink.path) && manager.fileExists(atPath: directory.path))
    }

    private static func packet(operation: String, original: Data, preview: Data, icon: Data,
                               identity: String? = nil, pack: String = "free.fixture") throws -> Data {
        let body = icon + original + preview
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let header = try JSONSerialization.data(withJSONObject: [
            "account":"fixture", "pack":pack, "operation":operation,
            "status":"ready", "iconLen":icon.count, "payloadSha256":digest,
            "items":[[
                "id": identity ?? AttachedSticker.identity(original), "caption":"测试表情",
                "originalLen":original.count,"thumbnailLen":preview.count
            ]]
        ])
        var littleSize = UInt32(header.count).littleEndian
        var packet = Data("XMP1".utf8)
        withUnsafeBytes(of: &littleSize) { packet.append(contentsOf: $0) }
        packet.append(header)
        packet.append(body)
        return packet
    }
}
