import Foundation

@main
private enum InboxCapacityChecks {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("account-fixture-inbox-v1.json")
        let raw = DiskInbox(url: path)
        let live = DiskInbox(url: path, liveCheckpoint: true)
        let account = "large_inbox_fixture"
        let epoch: TimeInterval = 1_700_000_000
        func row(_ n: Int, body: String = "fixture") -> ChatMessage {
            .init(id: String(100 + n), threadID: "peer", body: body, outgoing: false, timestamp: epoch + Double(n))
        }
        var older = InboxSnapshot(account: account)
        older.cursor = [1]
        older.messages = [row(1)]
        let legacy = try JSONEncoder().encode(older)
        try raw.save(legacy)
        precondition((try? live.load()) == legacy)
        let original = DemoStore(liveAccount: account, disk: live)
        precondition(original.snapshot == older && original.hasOpenLiveInbox)
        precondition((try? Data(contentsOf: path)) == legacy, "opening should not rewrite small existing files")

        var expanded = older
        expanded.cursor = [2]
        let long = String(repeating: "fixture-", count: 128)
        expanded.messages = (1...8_250).map { row($0, body: long) }
        expanded.unread = ["peer": expanded.messages.count]
        try expanded.validate(for: account)
        let bytes = try JSONEncoder().encode(expanded)
        precondition(bytes.count > InboxStorageEnvelope.plainLimit)
        try live.save(bytes)
        let stored = try Data(contentsOf: path)
        precondition(stored.count < bytes.count && stored != bytes)
        precondition((try? live.load()) == bytes)
        precondition((try? live.storedByteCount()) == Int64(stored.count))
        precondition(DemoStore(liveAccount: "another", disk: live).hasOpenLiveInbox == false)
        let reopened = DemoStore(liveAccount: account, disk: live)
        precondition(reopened.hasOpenLiveInbox && reopened.snapshot == expanded)
        await reopened.refreshLive(authorized: { true }) { cursor in
            precondition(cursor == [2])
            return .init(cursor: [3], hasMore: false, messages: [row(8_251)], deferred: [])
        }
        precondition(reopened.status == .updated(1) && reopened.unread(in: "peer") == 8_251)
        precondition(DemoStore(liveAccount: account, disk: live).snapshot == reopened.snapshot)

        // Corrupt length, hash, framing and appended payload must all fail
        // without resetting the file or reading an unbounded expansion.
        var incorrectSize = stored
        incorrectSize[9] = 0x7f
        var digest = stored
        digest[17] ^= 1
        for (index, invalid) in [incorrectSize, digest, Data(stored.dropLast()), stored + Data([0])].enumerated() {
            try invalid.write(to: path)
            let damaged = DemoStore(liveAccount: account, disk: live)
            precondition(!damaged.hasOpenLiveInbox && damaged.status == .failed, "invalid frame \(index) accepted")
            precondition((try? Data(contentsOf: path)) == invalid)
        }
        try stored.write(to: path)
        do {
            try live.save(Data(count: InboxStorageEnvelope.expandedLimit + 1))
            preconditionFailure("decoded-size ceiling should be enforced before writing")
        } catch InboxError.overLimit {}
        precondition((try? Data(contentsOf: path)) == stored)

        var full = InboxSnapshot(account: account)
        full.cursor = [8]
        full.messages = (1...InboxSnapshot.maxMessages).map { row($0) }
        try live.save(JSONEncoder().encode(full))
        let intact = try Data(contentsOf: path)
        let fullStore = DemoStore(liveAccount: account, disk: live)
        var didCommit = false
        await fullStore.refreshLive(authorized: { true }, didCommit: { didCommit = true }) { cursor in
            precondition(cursor == [8])
            return .init(cursor: [9], hasMore: false, messages: [row(InboxSnapshot.maxMessages + 1)], deferred: [])
        }
        precondition(fullStore.status == .storageLimit && !didCommit && fullStore.snapshot == full)
        precondition((try? Data(contentsOf: path)) == intact)
        print("Inbox capacity checks passed: legacy compatibility, >8 MiB/~8k records, bounded decoding, and protected cursor on a full inbox.")
    }
}
