import Foundation

private final class GroupDisk: InboxPersistence {
    var bytes: Data?
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws { bytes = data }
}

@MainActor
private final class GroupSender: TextSubmissionDriver {
    let account = "self"
    var submitted: [TextSubmission] = []
    var onSubmit: ((TextSubmission) -> Void)?
    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        submitted.append(intent)
        onSubmit?(intent)
        return .simulated
    }
}

@MainActor
@main
private enum GroupMentionChecks {
    static func main() async {
        if CommandLine.arguments.contains("--everyone-only") {
            await checksEveryone()
            return
        }
        let room = "library@chatroom"
        let disk = GroupDisk()
        let store = DemoStore(liveAccount: "self", disk: disk)
        let message = ChatMessage(id: "50", threadID: room, body: "alice:\nSee you", outgoing: false,
                                  timestamp: 1_700_000_000, mentionIDs: ["self"], groupSenderID: "alice")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [message], deferred: [])
        }
        precondition(store.verifiedSender(message) == nil && store.quoteOriginal(message.key) == nil)
        precondition(store.mentionsThisAccount(message))
        let selfMember = GroupMember(id: "self", displayName: "我")
        let alice = GroupMember(id: "alice", displayName: "艾丽斯", nickname: "Alice Li")
        let bob = GroupMember(id: "bob", displayName: "Bob")
        let partial = GroupRoster(room: room, version: 1, complete: false, members: [selfMember, alice])
        precondition(store.rememberRoster(partial, requested: room))
        precondition(!store.permitsMentions(["alice"], in: room))
        let complete = GroupRoster(room: room, version: 2, complete: true, members: [selfMember, alice, bob])
        precondition(store.rememberRoster(complete, requested: room))
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 1, rooms: 1, more: false, identities: ["alice", room])
        }
        precondition(store.rememberContact(.init(id: "alice", displayName: "采购联络人", nickname: "Alice Li",
                                                 alias: "AL_77"), requested: "alice"))
        let mixed = "ALICE\u{3000}采购\tLi 艾丽斯 AL_77"
        precondition(store.matchingGroupMembers(store.mentionChoices(room), query: mixed).map(\.id) == ["alice"])
        precondition(store.memberSearchDetails(alice) == ["Alice Li", "采购联络人", "AL_77"])
        precondition(store.matchingGroupMembers(store.mentionChoices(room), query: "采购 Bob").isEmpty)
        precondition(store.localMentionHistory(query: mixed, includeLocalNames: true).items.map(\.id) == [message.key])
        precondition(store.localMentionHistory(query: mixed, scopedTo: [room]).count == 0)
        precondition(store.localMentionHistory(query: mixed, scopedTo: [room], includeLocalNames: true).count == 0)
        precondition(store.verifiedSender(message) == alice && store.displayBody(message) == "See you")
        precondition(store.quoteOriginal(message.key)?.groupSenderID == "alice")
        precondition(!store.permitsMentions(["notify@all"], in: room))
        precondition(!store.permitsMentions(["alice", "alice"], in: room))
        precondition(!store.permitsMentions(["self"], in: room))
        let key = store.enqueueText("Thanks", to: room, quoting: message.key, mentioning: ["alice","bob"])!
        let sender = GroupSender()
        let sent = await store.submitText(key, confirmedRecipient: room, using: sender)
        precondition(sent && sender.submitted.first?.mentions == ["alice","bob"])
        precondition(sender.submitted.first?.body == "@艾丽斯\u{2005}@Bob\u{2005}Thanks")
        precondition(sender.submitted.first?.body.contains("采购联络人") == false)
        precondition(sender.submitted.first?.quote?.body == "See you")

        let queued = store.enqueueText("Later", to: room, mentioning: ["bob"])!
        let new = GroupRoster(room: room, version: 3, complete: true, members: [selfMember, alice])
        precondition(store.rememberRoster(new, requested: room))
        let reopened = DemoStore(liveAccount: "self", disk: disk)
        let blocked = await reopened.submitText(queued, confirmedRecipient: room, using: sender)
        precondition(!blocked && sender.submitted.count == 1)
        precondition(reopened.snapshot.messages.first { $0.key == queued }?.mentionIDs == ["bob"])
        precondition(reopened.snapshot.messages.first { $0.key == queued }?.delivery?.phase == .notSubmitted)
        print("Group member search and mention checks passed: cross-field matching, private-name separation, exact targets and no stale sends.")
    }

    private static func checksEveryone() async {
        let room = "library@chatroom"
        let disk = GroupDisk()
        let store = DemoStore(liveAccount: "self", disk: disk)
        let original = ChatMessage(id: "50", threadID: room, body: "alice:\nEarlier", outgoing: false,
                                   timestamp: 1_700_000_000, groupSenderID: "alice")
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [original], deferred: [])
        }
        let alice = GroupMember(id: "alice", displayName: "Alice")
        let owner = GroupMember(id: "self", displayName: "Owner", role: .owner)
        precondition(!store.canOfferMentionEveryone(in: room))
        precondition(store.rememberRoster(.init(room: room, version: 1, complete: false, members: [owner, alice]),
                                          requested: room))
        precondition(!store.canOfferMentionEveryone(in: room))
        precondition(store.rememberRoster(.init(room: room, version: 2, complete: true, members: [owner, alice]),
                                          requested: room))
        precondition(store.canOfferMentionEveryone(in: room))
        precondition(!store.permitsMentions(["notify@all"], in: room))
        precondition(!store.permitsMentions(["alice"], in: room, everyone: true))
        precondition(!store.permitsMentions([], in: "alice", everyone: true))
        let typed = store.enqueueText(MentionScope.everyonePrefix + "literal", to: room)!
        precondition(!store.queuedMentionsEveryone(typed))
        let key = store.enqueueText("Notice", to: room, quoting: original.key, mentionEveryone: true)!
        let row = store.snapshot.messages.first { $0.key == key }!
        precondition(row.mentionIDs == nil && row.localMentionEveryone == true &&
                     store.displayBody(row) == "@所有人\u{2005}Notice")
        let restored = DemoStore(liveAccount: "self", disk: disk)
        precondition(restored.queuedMentionsEveryone(key))
        let sender = GroupSender()
        sender.onSubmit = { intent in
            precondition(restored.ownsPendingMentionEveryone(intent))
            precondition(intent.body == MentionScope.everyonePrefix + "Notice" && intent.mentions.isEmpty &&
                         intent.mentionEveryone && intent.quote?.groupSenderID == "alice")
        }
        let sent = await restored.submitText(key, confirmedRecipient: room, using: sender)
        precondition(sent && sender.submitted.count == 1)
        let again = await restored.submitText(key, confirmedRecipient: room, using: sender)
        precondition(!again && sender.submitted.count == 1)

        let downgraded = restored.enqueueText("Future", to: room, mentionEveryone: true)!
        let member = GroupMember(id: "self", displayName: "Member")
        precondition(restored.rememberRoster(.init(room: room, version: 3, complete: true, members: [member, alice]),
                                             requested: room))
        let blocked = await restored.submitText(downgraded, confirmedRecipient: room, using: sender)
        precondition(!blocked && sender.submitted.count == 1 &&
                     restored.snapshot.messages.first { $0.key == downgraded }?.delivery?.phase == .notSubmitted)
        let admin = GroupMember(id: "self", displayName: "Admin", role: .admin)
        precondition(restored.rememberRoster(.init(room: room, version: 4, complete: true, members: [admin, alice]),
                                             requested: room))
        precondition(restored.canOfferMentionEveryone(in: room))
        print("Group everyone checks passed: separate intent, complete privileges, durable confirmation, scoped quote, and no replay.")
    }
}
