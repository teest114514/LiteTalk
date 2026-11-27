import Foundation

@main
private enum ChatlogAutomationImportChecks {
    static func main() async throws {
        let account = "fixture_account"
        let allowed = "https://hooks.example.net/chatlog"
        let file = Data("""
          {
            "last_account": "other_fixture",
            "accounts": [
              {"account":"other_fixture","hook_forward_all":true,"hook_keywords":"must-not-use"},
              {"account":"fixture_account","hook_paused":false,"hook_effective_at":100,
               "hook_keywords":"Urgent，urgent|合同","hook_keyword_mode":"text",
               "hook_forward_contacts":"fixture_peer, fixture_peer", "hook_forward_chatrooms":"fixture_room@chatroom",
               "hook_notify_mode":"native_text, post", "hook_native_targets":"fixture_target",
               "hook_post_url":"https://hooks.example.net/chatlog","hook_after_count":5,
               "data_key":"fake-db-key","img_key":"fake-image-key"}
            ]
          }
          """.utf8)
        let draft = try ChatlogAutomationImport.keyword(file, account: account, approvedWebhooks: [allowed])
        precondition(!draft.forwardAll && draft.words == ["Urgent", "合同"])
        precondition(draft.sources == ["fixture_peer", "fixture_room@chatroom"] && draft.targets == ["fixture_target"])
        precondition(draft.webhookURL == allowed && !draft.skippedWebhook && draft.skippedOptions)
        let notPinned = try ChatlogAutomationImport.keyword(file, account: account, approvedWebhooks: [allowed + "/other"])
        precondition(notPinned.skippedWebhook && notPinned.webhookURL == nil)
        precondition((try? ChatlogAutomationImport.keyword(file, account: "not_this_account", approvedWebhooks: [])) == nil)
        let duplicate = Data("""
            {"accounts":[{"account":"fixture_account"},{"account":"fixture_account"}]}
            """.utf8)
        precondition((try? ChatlogAutomationImport.keyword(duplicate, account: account, approvedWebhooks: [])) == nil)
        let oversized = Data(repeating: 0x20, count: ChatlogAutomationImport.limit + 1)
        precondition((try? ChatlogAutomationImport.keyword(oversized, account: account, approvedWebhooks: [])) == nil)
        let overTargets = Data("""
            {"accounts":[{"account":"fixture_account","hook_notify_mode":"native_wechat",
            "hook_native_targets":"a,b,c,d,e","hook_forward_all":true}]}
            """.utf8)
        precondition((try? ChatlogAutomationImport.keyword(overTargets, account: account, approvedWebhooks: [])) == nil)
        let approval = String(repeating: "a", count: 32)
        let rule = KeywordForwardRule(revision: UUID(), enabledAt: nil, forwardAll: draft.forwardAll, words: draft.words,
                                      sources: draft.sources, targets: draft.targets, webhookURL: draft.webhookURL,
                                      webhookApproval: approval)
        let enabled = rule.activated(at: .now)
        precondition(rule.enabledAt == nil && enabled.enabledAt != nil && enabled.revision == rule.revision)
        precondition(enabled.permitsWebhook(allowed, approvedURLs: [allowed], approval: approval))
        precondition(!enabled.permitsWebhook(allowed, approvedURLs: [allowed], approval: String(repeating: "b", count: 32)))

        let deep = Data("""
            {"hy_memory_api_key":"fixture-only-secret","hy_memory":{"model":"deepseek-reasoner"},
              "model":"not-selected","api_base":"https://untrusted.example"}
            """.utf8)
        let model = try ChatlogAutomationImport.deepSeek(deep)
        precondition(model.model == "deepseek-reasoner" && model.key == "fixture-only-secret")
        let defaultModel = try ChatlogAutomationImport.deepSeek(Data(#"{"apiKey":"fixture-only-secret"}"#.utf8))
        precondition(defaultModel.model == "deepseek-chat")
        precondition((try? ChatlogAutomationImport.deepSeek(Data(#"{"apiKey":"fixture-one","key":"fixture-two"}"#.utf8))) == nil)
        precondition((try? ChatlogAutomationImport.deepSeek(Data(#"{"api_key":"small"}"#.utf8))) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("chatlog.json")
        try file.write(to: url)
        let read = try await ChatlogAutomationImport.open(url) {
            try ChatlogAutomationImport.keyword($0, account: account, approvedWebhooks: [allowed])
        }
        precondition(read == draft)
        let link = directory.appendingPathComponent("symlink.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let wrong = try? await ChatlogAutomationImport.open(link) { try ChatlogAutomationImport.deepSeek($0) }
        precondition(wrong == nil)
        print("Chatlog import checks passed: exact account, route fence, model fields, and bounded file import.")
    }
}
