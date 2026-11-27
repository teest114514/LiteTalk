import Foundation

enum ChatlogImportError: Error {
    case invalidFile, accountNotFound, invalidRule, invalidModel

    var message: String {
        switch self {
        case .invalidFile: "文件不是受支持的 Chatlog JSON，或大小超出限制。"
        case .accountNotFound: "没有找到当前微信账号的唯一匹配。不会使用其他账号的设置。"
        case .invalidRule: "来源、收件人或关键词不符合本机规则的格式或数量限制。"
        case .invalidModel: "没有可导入的 DeepSeek 模型与密钥，或文件包含互相冲突的密钥。"
        }
    }
}

enum ChatlogAutomationImport {
    static let limit = 512 * 1024

    struct KeywordDraft: Equatable, Sendable {
        let forwardAll: Bool
        let words: [String]
        let sources: [String]
        let targets: [String]
        let webhookURL: String?
        let skippedWebhook: Bool
        let skippedOptions: Bool
    }

    struct DeepSeekDraft: Sendable {
        let model: String
        let key: String
    }

    private struct KeywordFile: Decodable {
        let accounts: [KeywordAccount]
    }

    private struct KeywordAccount: Decodable {
        let account: String
        let hook_keywords: String?
        let hook_keyword_mode: String?
        let hook_native_targets: String?
        let hook_notify_mode: String?
        let hook_post_url: String?
        let hook_before_count: Int?
        let hook_after_count: Int?
        let hook_forward_all: Bool?
        let hook_forward_contacts: String?
        let hook_forward_chatrooms: String?
    }

    private struct ModelFile: Decodable {
        struct Memory: Decodable { let model: String? }
        let hy_memory_api_key: String?
        let api_key: String?
        let apiKey: String?
        let key: String?
        let hy_memory: Memory?
        let model: String?
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard (1...limit).contains(data.count) else { throw ChatlogImportError.invalidFile }
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw ChatlogImportError.invalidFile }
    }

    static func keyword(_ data: Data, account: String, approvedWebhooks: [String]) throws -> KeywordDraft {
        let raw = try decode(KeywordFile.self, from: data)
        guard raw.accounts.count <= 128 else { throw ChatlogImportError.invalidFile }
        let matching = raw.accounts.filter { $0.account == account }
        guard !account.isEmpty, matching.count == 1, let match = matching.first else { throw ChatlogImportError.accountNotFound }
        func items(_ text: String?) -> [String] {
            let breaks = CharacterSet(charactersIn: ",，;；|\n\r")
            return (text ?? "").components(separatedBy: breaks)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let modes = Set((match.hook_notify_mode ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        let nativeModes: Set<String> = ["native_wechat", "native_text", "native_image", "native_voice"]
        let postModes: Set<String> = ["post", "webhook"]
        let selectedModes = modes.isEmpty ? ["post"] : modes
        let targetIDs = selectedModes.isDisjoint(with: nativeModes) ? [] : items(match.hook_native_targets)
        let contacts = items(match.hook_forward_contacts)
        let rooms = items(match.hook_forward_chatrooms)
        guard contacts.allSatisfy({ !$0.hasSuffix("@chatroom") }),
              rooms.allSatisfy({ $0.hasSuffix("@chatroom") }),
              let words = KeywordForwardRule.words(in: match.hook_keywords ?? "") else { throw ChatlogImportError.invalidRule }
        let webhook = (match.hook_post_url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let usePost = !selectedModes.isDisjoint(with: postModes)
        let exactApproved = usePost && KeywordWebhookTarget.valid(webhook) && approvedWebhooks.contains(webhook)
        let result = KeywordForwardRule(revision: UUID(), enabledAt: nil, forwardAll: match.hook_forward_all == true,
            words: words, sources: Set(contacts + rooms).sorted(), targets: Set(targetIDs).sorted(),
            webhookURL: exactApproved ? webhook : nil)
        guard result.valid(account: account) else { throw ChatlogImportError.invalidRule }
        let mode = (match.hook_keyword_mode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let notCopied = (match.hook_before_count ?? 0) != 0 || (match.hook_after_count ?? 0) != 0 ||
            !(mode.isEmpty || mode == "text") || !selectedModes.isSubset(of: nativeModes.union(postModes))
            || !selectedModes.isDisjoint(with: ["native_image", "native_voice"])
        return .init(forwardAll: result.forwardAll, words: result.words, sources: result.sources, targets: result.targets,
                     webhookURL: result.webhookURL, skippedWebhook: usePost && !webhook.isEmpty && !exactApproved,
                     skippedOptions: notCopied)
    }

    static func deepSeek(_ data: Data) throws -> DeepSeekDraft {
        let raw = try decode(ModelFile.self, from: data)
        func trimmed(_ value: String?) -> String? {
            let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let keys = Set([raw.hy_memory_api_key, raw.api_key, raw.apiKey, raw.key].compactMap(trimmed))
        let model = trimmed(raw.hy_memory?.model) ?? trimmed(raw.model) ?? "deepseek-chat"
        guard keys.count == 1, let key = keys.first,
              (1...128).contains(model.utf8.count), model.utf8.allSatisfy({ (33...126).contains($0) }),
              (8...512).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw ChatlogImportError.invalidModel }
        return .init(model: model, key: key)
    }

    static func open<T: Sendable>(_ url: URL, parse: @escaping @Sendable (Data) throws -> T) async throws -> T {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let file = try OutgoingFile.read(url, limit: limit)
            try Task.checkCancellation()
            return try parse(file.bytes)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
