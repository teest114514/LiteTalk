import Foundation

private final class CoverTestDisk: InboxPersistence {
    var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
}

@MainActor
@main
private enum ChannelsCoverChecks {
    static func main() async {
        let store = DemoStore(liveAccount: "fixture_owner", disk: CoverTestDisk())
        let thread = "fixture_peer"
        let payload = Data(repeating: 0x52, count: 24 * 1024)
        let older = LinkCard(kind: .channels, title: nil, summary: "fixture post", url: nil, source: nil,
                             durationSeconds: 19, channelsPacket: payload)
        var newer = older
        newer.hasChannelsCover = true
        var video = ChatMessage(id: "1101", threadID: thread, body: "链接卡片", outgoing: false, timestamp: 100)
        video.attachedLink = older
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [video], deferred: [])
        }
        precondition(store.channelsCoverEvidence(for: video.key) == payload)
        video.attachedLink = newer
        var onlyCover = newer
        onlyCover.channelsPacket = nil
        onlyCover.channelsCoverPacket = payload
        let stills = (0..<23).map { i -> ChatMessage in
            var row = ChatMessage(id: String(1200 + i), threadID: thread, body: "链接卡片", outgoing: false, timestamp: Double(101 + i))
            row.attachedLink = onlyCover
            return row
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [video] + stills, deferred: [])
        }
        precondition(store.snapshot.cursor == [2])
        precondition(store.link(for: video.key)?.hasChannelsCover == true)
        precondition(store.channelsCard(for: stills.last!.key) == nil)
        precondition(store.channelsCoverEvidence(for: stills.first!.key) == nil)
        precondition(store.channelsCoverEvidence(for: stills.last!.key) == payload)
        var foreign = newer
        foreign.channelsPacket = Data([7])
        precondition(older.mergingChannelsEvidence(from: foreign) == nil)
        let exact = ChannelsCoverReply(thread: thread, serverId: video.id, pixels: Data([1]))
        precondition(exact.matches(video.key))
        precondition(!exact.matches(.init(threadID: "foreign", serverOrLocalID: video.id)))
        let epoch = UUID()
        let request = ChannelsCoverRequest(key: video.key, epoch: epoch, evidence: payload)
        let changed = ChannelsCoverRequest(key: video.key, epoch: epoch, evidence: Data([0x99]))
        let reopened = ChannelsCoverRequest(key: video.key, epoch: UUID(), evidence: payload)
        var cache = ForegroundImageCache<ChannelsCoverRequest, ChannelsCoverRead<String>>(limit: 2)
        let clock = ContinuousClock.now
        let retryAt = clock + ChannelsCoverRetryPolicy.delay
        cache.put(.retry(retryAt), for: request, at: clock, lifetime: ChannelsCoverRetryPolicy.delay)
        if case .retry(let deadline) = cache.get(request, at: clock)?.value {
            precondition(deadline == retryAt)
        } else { preconditionFailure("temporary cover error is not reusable as a retry") }
        precondition(cache.get(changed, at: clock) == nil && cache.get(reopened, at: clock) == nil)
        precondition(cache.get(request, at: retryAt) == nil, "retry must be eligible on its deadline")
        precondition(ChannelsCoverRetryPolicy.visibleAttempts == 2)
        precondition(ChannelsCoverRetryPolicy.isTemporary(error: "busy", missingReply: false))
        precondition(ChannelsCoverRetryPolicy.isTemporary(error: "transport_unavailable", missingReply: false))
        precondition(ChannelsCoverRetryPolicy.isTemporary(error: nil, missingReply: true))
        for terminal in ["media_unavailable", "cancelled", "approval_required", "invalid_request"] {
            precondition(!ChannelsCoverRetryPolicy.isTemporary(error: terminal, missingReply: false))
        }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [3], hasMore: false, messages: [], deferred: [], recalls: [video.serviceKey])
        }
        precondition(store.channelsCoverEvidence(for: video.key) == nil)
        print("Channels cover checks passed: exact evidence, retry expiry, account epoch, budget and recall.")
    }
}
