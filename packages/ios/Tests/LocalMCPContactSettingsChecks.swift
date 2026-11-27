import Foundation

private final class ContactSettingDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        guard !denied else { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
private struct ContactSettingDriver: ContactRemarkDriver, ContactPrivacyDriver {
    let account: String
    var remark: (ContactRemarkAttempt) -> ContactRemarkResult = { _ in preconditionFailure("Unexpected remark write") }
    var privacy: (ContactPrivacyAttempt) -> ContactPrivacyResult = { _ in preconditionFailure("Unexpected privacy write") }
    func submitContactRemark(_ claim: ContactRemarkAttempt) async -> ContactRemarkResult { remark(claim) }
    func submitContactPrivacy(_ claim: ContactPrivacyAttempt) async -> ContactPrivacyResult { privacy(claim) }
}

@main
@MainActor
private enum LocalMCPContactSettingsChecks {
    static func main() async throws {
        let disk = ContactSettingDisk()
        let account = "fixture_self", peer = "fixture_peer", other = "fixture_other", thread = "fixture@chatroom"
        let store = DemoStore(liveAccount: account, disk: disk)
        await store.refreshLive(authorized: { true }) { _ in
            .init(cursor: [1], hasMore: false, messages: [
                .init(id: "10", threadID: thread, body: "Fixture", outgoing: false, timestamp: 1_700_000_000)
            ], deferred: [])
        }
        await store.refreshDirectory(authorized: { true }) { _ in
            .init(contacts: 2, rooms: 1, more: false, identities: [peer, other, thread])
        }
        let old = ContactRemarkSnapshot(remark: "Private fixture label", version: String(repeating: "a", count: 64),
                                        profile: .init(id: peer, displayName: "Private fixture label", nickname: "Public Nick"))
        precondition(store.observeContactRemark(old, requested: peer))
        let initial = disk.bytes
        let queue = LocalMCPRequests(permitted: { true })
        func grant(_ store: DemoStore, _ queue: LocalMCPRequests?, contacts: Bool = true, changes: Bool = true) -> LocalMCPService {
            LocalMCPService(store: store, threads: [thread], summaries: nil, requests: queue, includeContacts: contacts,
                            includeContactSettings: changes, permitted: { true })!
        }
        let enabled = grant(store, queue)
        let readonly = grant(store, nil), off = grant(store, queue, changes: false), noContact = grant(store, queue, contacts: false)
        let tool = "wechat_contact_settings"
        let tokens = contactIDs(enabled)
        let id = tokens[peer]!, otherID = tokens[other]!
        let encodedContacts = try JSONSerialization.data(withJSONObject: call(enabled, "wechat_contacts", ["action": "list"])!)
        precondition(encodedContacts.range(of: Data(old.remark.utf8)) == nil && tokens[thread] == nil)
        precondition(tools(enabled).contains(tool) && [readonly, off, noContact].allSatisfy { !tools($0).contains(tool) })
        let args: [String: Any] = ["action": "remark", "contactId": id, "idempotencyKey": "clear", "remark": ""]
        func request(_ overrides: [String: Any] = [:]) -> [String: Any]? {
            call(enabled, tool, args.merging(overrides) { _, new in new })
        }
        precondition(call(off, tool, args.merging(["contactId": contactIDs(off)[peer]!]) { _, new in new }) == nil)
        for invalid: [String: Any] in [
            ["contactId": peer], ["contactId": UUID().uuidString], ["remark": " trailing "],
            ["remark": "bad\nline"], ["field": "chats_only"], ["remark": String(repeating: "长", count: 100)]
        ] { precondition(request(invalid) == nil && queue.current == nil) }
        let staged = request()!
        let remarkRequest = UUID(uuidString: staged["requestId"] as! String)!
        precondition(staged["status"] as? String == "awaiting_confirmation" && disk.bytes == initial)
        precondition(request()?["requestId"] as? String == remarkRequest.uuidString && request(["contactId": otherID]) == nil)
        let reject = ContactSettingDriver(account: account)
        let denied = await store.updateContactRemark(from: old, desired: "", permitted: { queue.owns(remarkRequest) }, using: reject)
        precondition(denied.status == .notSubmitted && disk.bytes == initial)
        precondition(queue.begin(remarkRequest, expecting: .reviewContactSetting) == nil && queue.begin(remarkRequest) != nil)
        queue.finishContactSettingCheck(remarkRequest, baseline: .remark(old), unresolved: false)
        precondition(queue.status(remarkRequest)?.contactSettingBaseline == .remark(old) && !queue.owns(remarkRequest))
        let poll = call(enabled, "xiaomei_request_status", ["requestId": remarkRequest.uuidString])!
        precondition(Set(poll.keys) == ["requestId", "status", "submitted", "retryable", "action"])
        precondition(queue.begin(remarkRequest, expecting: .reviewContactSetting) != nil)
        let cleared = ContactRemarkSnapshot(remark: "", version: String(repeating: "b", count: 64),
                                            profile: .init(id: peer, displayName: "Public Nick", nickname: "Public Nick"))
        let clearDriver = ContactSettingDriver(account: account, remark: { claim in
            precondition(claim.expectedVersion == old.version && claim.peer == peer && claim.desired.isEmpty)
            precondition(store.ownsPendingRemark(claim))
            return .init(.confirmed, observed: cleared)
        })
        let applied = await store.updateContactRemark(from: old, desired: "", permitted: { queue.owns(remarkRequest) }, using: clearDriver)
        queue.finish(remarkRequest, as: .remark(applied.status))
        precondition(applied.status == .confirmed && store.contactRemarkAttempt(for: peer) == nil)
        precondition(queue.status(remarkRequest)?.contactSettingBaseline == nil)

        let privacyArgs: [String: Any] = ["action": "privacy", "contactId": id, "idempotencyKey": "chats-only",
                                           "field": "chats_only", "value": true]
        precondition(call(enabled, tool, privacyArgs.merging(["value": 1]) { _, new in new }) == nil)
        let privacyStage = call(enabled, tool, privacyArgs)!
        let privacyRequest = UUID(uuidString: privacyStage["requestId"] as! String)!
        let settings = ContactPrivacySnapshot(peer: peer, version: String(repeating: "c", count: 64),
                                               settings: .init(hideMyPosts: true))
        let changed = LocalMCPContactSetting.Field.chatsOnly.desired(true, from: settings.settings)!
        precondition(changed.chatsOnly && changed.hideMyPosts && !changed.hideTheirPosts)
        precondition(LocalMCPContactSetting.Field.hideTheirPosts.desired(true, from: changed) == nil)
        precondition(queue.begin(privacyRequest) != nil)
        queue.finishContactSettingCheck(privacyRequest, baseline: .privacy(settings), unresolved: false)
        precondition(queue.begin(privacyRequest, expecting: .reviewContactSetting) != nil)
        var writes = 0
        let privacyDriver = ContactSettingDriver(account: account, privacy: { claim in
            writes += 1
            let persisted = try! JSONDecoder().decode(InboxSnapshot.self, from: disk.bytes!)
            precondition(claim.peer == peer && claim.expectedVersion == settings.version && claim.desired == changed)
            precondition(persisted.privacyAttempts == [claim] && store.ownsPendingPrivacy(claim))
            return .init(.needsReview)
        })
        disk.denied = true
        let blocked = await store.updateContactPrivacy(from: settings, desired: changed, permitted: { queue.owns(privacyRequest) }, using: privacyDriver)
        disk.denied = false
        precondition(blocked.status == .notSubmitted && writes == 0)
        let uncertain = await store.updateContactPrivacy(from: settings, desired: changed, permitted: { queue.owns(privacyRequest) }, using: privacyDriver)
        queue.finish(privacyRequest, as: .privacy(uncertain.status))
        precondition(uncertain.status == .needsReview && writes == 1)
        let restarted = DemoStore(liveAccount: account, disk: disk)
        let repeatWrite = await restarted.updateContactPrivacy(from: settings, desired: changed, using: reject)
        precondition(repeatWrite.status == .notSubmitted && restarted.contactPrivacyAttempt(for: peer) != nil)
        let freshQueue = LocalMCPRequests(permitted: { true })
        let newGrant = grant(restarted, freshQueue)
        let newArgs = privacyArgs.merging(["contactId": contactIDs(newGrant)[peer]!]) { _, new in new }
        let retry = UUID(uuidString: call(newGrant, tool, newArgs)!["requestId"] as! String)!
        precondition(freshQueue.begin(retry) != nil)
        freshQueue.finishContactSettingCheck(retry, baseline: .privacy(settings), unresolved: restarted.contactPrivacyAttempt(for: peer) != nil)
        precondition(freshQueue.status(retry)?.phase == .uncertain && freshQueue.current == nil && writes == 1)
        print("LocalMCPContactSettingsChecks: scope, two phone steps, private result, remark clearing, exact privacy change and no uncertain replay passed")
    }

    private static func contactIDs(_ grant: LocalMCPService) -> [String: String] {
        let items = call(grant, "wechat_contacts", ["action": "list"])!["items"] as! [[String: Any]]
        return Dictionary(uniqueKeysWithValues: items.map { ($0["username"] as! String, $0["id"] as! String) })
    }

    private static func tools(_ grant: LocalMCPService) -> [String] {
        (rpc(grant, "tools/list", [:])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    private static func call(_ grant: LocalMCPService, _ tool: String, _ args: [String: Any]) -> [String: Any]? {
        guard let result = rpc(grant, "tools/call", ["name": tool, "arguments": args.merging(["accountId": "iphone"]) { a, _ in a }]),
              result["isError"] as? Bool != true, let content = result["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    private static func rpc(_ grant: LocalMCPService, _ method: String, _ params: [String: Any]) -> [String: Any]? {
        let rpc = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = grant.respond(to: rpc)
        guard answer.status == 200, let envelope = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        else { return nil }
        return envelope["result"] as? [String: Any]
    }
}
