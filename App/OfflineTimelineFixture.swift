#if OFFLINE_UI_TEST_HOST
import Foundation
import SwiftUI

/// Separate offline bundle only. This never consults the live account,
/// the Keychain, the chat database of the production app, or a CDN.
@MainActor
struct OfflineTimelineFixture: View {
    static let launchFlag = "--offline-timeline-benchmark"
    static let baselineFlag = "--offline-timeline-unbounded"
    static let lastBody = "样本消息 2400"
    private static let account = "fixture_timeline_owner"
    private static let thread = "fixture_timeline_peer"
    @State private var store: DemoStore?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let store {
                    NavigationLink {
                        Conversation(chat: .init(id: Self.thread, title: "性能样本", symbol: "bubble.left",
                                                 tint: 0, group: false), store: store)
                    } label: {
                        Text("打开性能样本")
                    }
                    .accessibilityIdentifier("offline.timeline.open")
                } else if failed {
                    Text("无法创建离线性能样本").accessibilityIdentifier("offline.timeline.failed")
                } else {
                    ProgressView("准备离线历史样本")
                }
            }
        }
        .task {
            guard store == nil, !failed else { return }
            do { store = try await Self.open() }
            catch is CancellationError {}
            catch { failed = true }
        }
    }

    private static func open() async throws -> DemoStore {
        let account = Self.account, thread = Self.thread
        let worker = Task.detached(priority: .userInitiated) {
            let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let root = caches.appendingPathComponent("timeline-benchmark-v1", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let legacy = DiskInbox(url: root.appendingPathComponent("fixture-inbox.json"), liveCheckpoint: true)
            let database = SQLiteInbox(legacy: legacy)
            if try database.load(account: account, light: true).generation == nil {
                var snapshot = InboxSnapshot(account: account)
                snapshot.cursor = [1]
                var rows: [ChatMessage] = []
                rows.reserveCapacity(120_000)
                for index in 1...120_000 {
                    if index.isMultiple(of: 512) { try Task.checkCancellation() }
                    let peer = index <= 2400 ? thread : "fixture_peer_\(index % 59)"
                    var message = ChatMessage(id: String(index), threadID: peer, body: "样本消息 \(index)",
                                              outgoing: index.isMultiple(of: 3),
                                              timestamp: 1_700_000_000 + Double(index))
                    // Metadata/no-source placeholders only; no CDN or live audio/video.
                    if peer == thread, index < 2400 {
                        switch index % 14 {
                        case 0: message.attachedImage = .init(variants: [], protectedPacket: nil)
                        case 1: message.attachedVideo = .init(seconds: 5, copies: [], protectedPacket: nil)
                        case 2: message.attachedSticker = .init(digest: nil, protectedPacket: nil)
                        default: break
                        }
                    }
                    rows.append(message)
                }
                snapshot.messages = rows
                let generation = try database.initialize(snapshot)
                try database.ensureTimeline(account: account, generation: generation)
                try database.finishMigration()
            }
            return legacy
        }
        let disk = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard let store = await DemoStore.openLiveInbox(account: account, disk: disk,
                                                        sqlite: SQLiteInbox(legacy: disk), permitted: { true }),
              store.hasOpenLiveInbox else { throw InboxError.invalidSnapshot }
        return store
    }
}
#endif
