import Foundation

@main
private enum InboxCapacityChecks {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.contains("--async-open-only") {
            try await checkAsyncOpen()
            return
        }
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

    @MainActor
    private static func checkAsyncOpen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("account-inbox.json")
        let disk = DiskInbox(url: path, liveCheckpoint: true)
        let account = "async_inbox_fixture"
        var inspections = 0
        let revoked = await DemoStore.openLiveInbox(account: account, disk: disk) {
            inspections += 1
            return inspections == 1
        }
        precondition(revoked == nil && inspections == 2, "recheck authorization after asynchronous preparation")
        precondition(!FileManager.default.fileExists(atPath: path.path), "revoked preparation must not initialize a missing inbox")
        let denied = await DemoStore.openLiveInbox(account: account, disk: disk, permitted: { false })
        precondition(denied == nil && !FileManager.default.fileExists(atPath: path.path))

        var snapshot = InboxSnapshot(account: account)
        snapshot.cursor = [12]
        let body = String(repeating: "fixture-", count: 128)
        snapshot.messages = (1...8_250).map { n in
            .init(id: String(100 + n), threadID: "fixture_peer", body: body, outgoing: false,
                  timestamp: 1_700_000_000 + Double(n))
        }
        let json = try JSONEncoder().encode(snapshot)
        precondition(json.count > InboxStorageEnvelope.plainLimit)
        try disk.save(json)
        let encoded = try Data(contentsOf: path)
        let opened = await DemoStore.openLiveInbox(account: account, disk: disk, permitted: { true })
        precondition(opened?.hasOpenLiveInbox == true && opened?.snapshot == snapshot)
        precondition((try? Data(contentsOf: path)) == encoded, "opening a settled checkpoint should not rewrite it")
        let other = await DemoStore.openLiveInbox(account: "alternate", disk: disk, permitted: { true })
        precondition(other?.hasOpenLiveInbox == false && other?.snapshot.messages.isEmpty == true)
        precondition((try? Data(contentsOf: path)) == encoded)
        let corrupt = encoded + Data([0])
        try corrupt.write(to: path)
        let damaged = await DemoStore.openLiveInbox(account: account, disk: disk, permitted: { true })
        precondition(damaged?.hasOpenLiveInbox == false && damaged?.status == .failed)
        precondition((try? Data(contentsOf: path)) == corrupt, "invalid local data must not be overwritten")
        print("Async inbox checks passed: compressed checkpoint, authorization recheck, account isolation and no writes on invalid local data.")
    }
}
