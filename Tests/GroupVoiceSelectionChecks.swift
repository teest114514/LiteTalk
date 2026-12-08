import Foundation

@main
private enum GroupVoiceSelectionChecks {
    static func main() throws {
        let group = "room@chatroom"
        let members = [
            GroupMember(id: "self", displayName: "我"),
            GroupMember(id: "member_a", displayName: "小雨"),
            GroupMember(id: "member_b", displayName: "小雨"),
        ]
        let full = GroupRoster(room: group, version: 1, complete: true, members: members)
        let partial = GroupRoster(room: group, version: 1, complete: false, members: members)
        let candidates = GroupVoiceSelection.candidates(in: full, group: group, account: "self")
        precondition(candidates.map(\.id) == ["member_a", "member_b"])
        precondition(GroupVoiceSelection.candidates(in: partial, group: group, account: "self").isEmpty)
        precondition(GroupVoiceSelection.candidates(in: full, group: "other@chatroom", account: "self").isEmpty)
        precondition(GroupVoiceSelection.candidates(in: full, group: group, account: "outside").isEmpty)
        precondition(GroupVoiceSelection.selected(["member_a", "member_b"], from: candidates)?.count == 2)
        precondition(GroupVoiceSelection.selected(["member_a", "MEMBER_A"], from: candidates) == nil)
        precondition(GroupVoiceSelection.selected(["member_a", "outside"], from: candidates) == nil)
        precondition(GroupVoiceSelection.selected([], from: candidates) == nil)

        let payload = Data("""
        {"id":"call","phase":"ready","invitationSummary":{"submitted":1,"rejected":1,"unknown":0,
        "verificationRequired":false},"inviteResult":{"id":"second","status":"unconfirmed","summary":null}}
        """.utf8)
        let receipt = try JSONDecoder().decode(VoiceCallReceipt.self, from: payload)
        precondition(receipt.invitationSummary?.text == "已受理 1 · 未受理 1")
        precondition(receipt.inviteResult?.id == "second" && receipt.inviteResult?.status == .unconfirmed)
        print("Group voice member selection and invitation receipt checks passed.")
    }
}
