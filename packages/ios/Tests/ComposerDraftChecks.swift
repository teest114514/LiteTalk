import Foundation

private final class ComposerFixtureDisk: InboxPersistence {
    var data: Data?
    var rejectWrites = false
    func load() throws -> Data? { data }
    func save(_ data: Data) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

@MainActor @main
private enum ComposerDraftChecks {
    static func main() async {
        let owner = "fixture_owner", peer = "fixture_peer", group = "fixture_group@chatroom"
        let disk = ComposerFixtureDisk()
        var store = DemoStore(liveAccount: owner, disk: disk)
        let original = ChatMessage(id: "1001", threadID: peer, body: "引用源", outgoing: false, timestamp: 100)
        let groupMessage = ChatMessage(id: original.id, threadID: group, body: "群消息", outgoing: false, timestamp: 101)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original, groupMessage], deferred: [])
        }

        let draft = input("  保留原始字符 [微笑]\n", quote: original.key)
        let foreignQuote = input("不保存", quote: groupMessage.key)
        precondition(store.savedComposerDraft(in: peer) == nil)
        precondition(store.snapshot.messages.count == 2)
        guard case .unavailable = store.writeComposerDraft(foreignQuote, in: peer, expectedRevision: nil),
              case .unavailable = store.writeComposerDraft(input("不保存", mentions: ["member"]), in: peer, expectedRevision: nil),
              case .unavailable = store.writeComposerDraft(input(String(repeating: "字", count: 1366)), in: peer, expectedRevision: nil),
              case .saved(let first?) = store.writeComposerDraft(draft, in: peer, expectedRevision: nil)
        else { preconditionFailure("draft validation or initial write failed") }

        let groupDraft = input("需要复核权限", mentions: ["fixture_member"])
        guard case .saved(let memberDraft?) = store.writeComposerDraft(groupDraft, in: group, expectedRevision: nil)
        else { preconditionFailure("group draft was not persisted") }
        precondition(store.snapshot.messages.count == 2) // Saving a draft doesn't enqueue a send.

        store = DemoStore(liveAccount: owner, disk: disk)
        precondition(store.savedComposerDraft(in: peer) == first)
        precondition(store.savedComposerDraft(in: group) == memberDraft)
        let wrongAccount = DemoStore(liveAccount: "fixture_other", disk: disk)
        precondition(wrongAccount.savedComposerDraft(in: peer) == nil)

        let competing = input("另一个编辑框更新", quote: original.key)
        guard case .saved(let second?) = store.writeComposerDraft(competing, in: peer, expectedRevision: first.revision),
              case .stale = store.writeComposerDraft(input(""), in: peer, expectedRevision: first.revision) else {
            preconditionFailure("stale editor was not fenced")
        }
        let beforeQueue = disk.data
        precondition(store.enqueueText(draft.text, to: peer, quoting: original.key,
                                       consuming: .editor(expectedRevision: first.revision)) == nil)
        precondition(disk.data == beforeQueue && store.savedComposerDraft(in: peer) == second)
        let groupRejected = store.enqueueText(groupDraft.text, to: group, mentioning: groupDraft.mentions,
                                              consuming: .editor(expectedRevision: memberDraft.revision))
        precondition(groupRejected == nil && store.savedComposerDraft(in: group) == memberDraft)

        guard case .saved(let everyone?) = store.writeComposerDraft(input("全体", everyone: true), in: group,
                                                                    expectedRevision: memberDraft.revision)
        else { preconditionFailure("all-members intent was not retained") }
        precondition(everyone.input.mentionEveryone && everyone.input.mentions.isEmpty)
        precondition(store.enqueueText(everyone.input.text, to: group, mentionEveryone: true,
                                       consuming: .editor(expectedRevision: everyone.revision)) == nil)
        precondition(store.savedComposerDraft(in: group) == everyone)

        disk.rejectWrites = true
        let failBefore = disk.data
        precondition(store.enqueueText(competing.text, to: peer, quoting: original.key,
                                       consuming: .editor(expectedRevision: second.revision)) == nil)
        precondition(disk.data == failBefore && store.savedComposerDraft(in: peer) == second)
        precondition(store.snapshot.messages.filter(\.isLocal).isEmpty)
        disk.rejectWrites = false

        let key = store.enqueueText(competing.text, to: peer, quoting: original.key,
                                    consuming: .editor(expectedRevision: second.revision))
        precondition(key != nil)
        store = DemoStore(liveAccount: owner, disk: disk)
        precondition(store.savedComposerDraft(in: peer) == nil && store.savedComposerDraft(in: group) == everyone)
        precondition(store.snapshot.messages.filter(\.isLocal).map(\.key) == [key!])
        precondition(store.enqueueText(competing.text, to: peer, quoting: original.key,
                                       consuming: .editor(expectedRevision: second.revision)) == nil)

        guard case .saved(let recalledDraft?) = store.writeComposerDraft(draft, in: peer, expectedRevision: nil)
        else { preconditionFailure("new draft could not be stored") }
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [2], hasMore: false, messages: [], deferred: [], recalls: [original.key])
        }
        precondition(store.savedComposerDraft(in: peer)?.input.quote == original.key)
        precondition(store.enqueueText(draft.text, to: peer, quoting: original.key,
                                       consuming: .editor(expectedRevision: recalledDraft.revision)) == nil)
        precondition(store.savedComposerDraft(in: peer) == recalledDraft)
        print("Composer draft checks passed: account/thread isolation, stale editor, atomic outbox, and quote/mention authorization.")
    }

    private static func input(_ text: String, quote: MessageKey? = nil, mentions: [String] = [],
                              everyone: Bool = false) -> ConversationComposerDraft {
        .init(text: text, quote: quote, mentions: mentions, mentionEveryone: everyone)
    }
}
