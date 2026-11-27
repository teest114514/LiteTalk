import Foundation

struct SummaryModelConfiguration: Codable, Equatable {
    let revision: UUID
    let endpoint: String
    let model: String
    let key: String

    static func validEndpoint(_ url: String) -> Bool {
        url.hasSuffix("/chat/completions") && KeywordWebhookTarget.valid(url)
    }

    var valid: Bool {
        Self.validEndpoint(endpoint) &&
            (1...128).contains(model.utf8.count) && model.utf8.allSatisfy { (33...126).contains($0) } &&
            (8...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    func permits(revision: UUID, approved: [String]) -> Bool {
        self.revision == revision && approved.contains(endpoint) && valid
    }
}

#if os(iOS)
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum SummaryModelIssue: Error {
    case configuration, authentication, rateLimited, unavailable, invalidReply, interrupted, storage

    init(code: String?) {
        switch code {
        case "model_configuration": self = .configuration
        case "model_authentication": self = .authentication
        case "model_rate_limited": self = .rateLimited
        case "model_invalid_response": self = .invalidReply
        case "cancelled": self = .interrupted
        default: self = .unavailable
        }
    }

    var title: String {
        switch self {
        case .configuration: String(localized: "请核对接收地址、模型名和密钥。")
        case .authentication: String(localized: "外部服务未接受密钥。")
        case .rateLimited: String(localized: "外部服务限流，请稍后再试。")
        case .unavailable: String(localized: "接收端不可用或当前连接正忙。")
        case .invalidReply: String(localized: "外部服务未返回可用的摘要内容。")
        case .interrupted: String(localized: "应用或账号状态变化，请重新测试。")
        case .storage: String(localized: "不能写入钥匙串。请确认 iPhone 已设定锁屏密码。")
        }
    }
}

enum SummaryModelVault {
    private static func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.agentwechat.xiaomei.summary-model.v1",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    static func load(account: String) throws -> SummaryModelConfiguration? {
        var lookup = query(account: account)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data, bytes.count <= 4096,
              let config = try? JSONDecoder().decode(SummaryModelConfiguration.self, from: bytes), config.valid
        else { throw SummaryModelIssue.storage }
        return config
    }

    static func store(_ config: SummaryModelConfiguration?, account: String) throws {
        let lookup = query(account: account)
        guard let config else {
            let status = SecItemDelete(lookup as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SummaryModelIssue.storage }
            return
        }
        guard config.valid else { throw SummaryModelIssue.configuration }
        let bytes = try JSONEncoder().encode(config)
        let attributes: [String: Any] = [
            kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        ]
        let status = SecItemUpdate(lookup as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound,
              SecItemAdd(lookup.merging(attributes) { _, right in right } as CFDictionary, nil) == errSecSuccess
        else { throw SummaryModelIssue.storage }
    }
}

@MainActor
struct SummaryGenerationPlan {
    let permitted: () -> Bool
    let generate: (String) async throws -> String

    static func select(rule: LocalSummaryRule, board: LocalScheduledSummary, store: DemoStore,
                       workspace: NativeWorkspace, allowed: @escaping () -> Bool) -> Self? {
        guard allowed() else { return nil }
        guard let revision = rule.externalModelRevision else {
            return LocalSummaryEngine.ready ? .init(permitted: allowed, generate: LocalSummaryEngine.generate) : nil
        }
        guard let config = board.externalModel,
              config.permits(revision: revision, approved: workspace.summaryModelURLs),
              let scope = workspace.cloudSummaryScope(store: store) else { return nil }
        let permitted = {
            allowed() && board.externalModel?.revision == revision && workspace.cloudSummaryScope(store: store) == scope
        }
        return .init(permitted: permitted) { prompt in
            guard permitted() else { throw SummaryModelIssue.interrupted }
            let result = try await workspace.completeSummary(config, prompt: prompt, store: store, scope: scope)
            guard permitted(), let result else { throw SummaryModelIssue.interrupted }
            return result
        }
    }
}

@MainActor
struct SummaryModelSettingsPanel: View {
    let board: LocalScheduledSummary
    let store: DemoStore
    let workspace: NativeWorkspace
    let permitted: () -> Bool
    @Environment(\.scenePhase) private var scene
    @State private var endpoint: String?
    @State private var model = ""
    @State private var secret = ""
    @State private var loaded = false
    @State private var testing = false
    @State private var confirmTest = false
    @State private var confirmStop = false
    @State private var feedback: String?
    @State private var choosingChatlogModel = false
    @State private var modelImportTask: Task<Void, Never>?
    @State private var modelImportLease: UUID?
    @State private var modelImportGeneration = UUID()
    @State private var importedForDeepSeek = false

    private var draft: SummaryModelConfiguration? {
        guard let endpoint, workspace.summaryModelURLs.contains(endpoint),
              !importedForDeepSeek || endpoint == DirectPhoneProfile.deepSeekEndpoint else { return nil }
        let existing = board.externalModel
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = SummaryModelConfiguration(revision: UUID(), endpoint: endpoint,
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            key: key.isEmpty && existing?.endpoint == endpoint ? existing?.key ?? "" : key)
        return value.valid ? value : nil
    }

    var body: some View {
        Form {
            if permitted() {
                Section {
                    LabeledContent(String(localized: "本机模型"), value: LocalSummaryEngine.ready ? String(localized: "可用") : String(localized: "暂不可用"))
                } footer: {
                    Text("规则默认使用 Apple 的本机模型，不会把摘录发到外部。")
                }
                if !workspace.summaryModelURLs.isEmpty {
                    Section {
                        Picker("外部接收地址", selection: $endpoint) {
                            Text(String(localized: "请选择")).tag(nil as String?)
                            ForEach(workspace.summaryModelURLs, id: \.self) { url in
                                Text(verbatim: url).tag(url as String?)
                            }
                        }
                        .onChange(of: endpoint) {
                            if importedForDeepSeek && endpoint != DirectPhoneProfile.deepSeekEndpoint {
                                secret = ""
                                importedForDeepSeek = false
                            }
                            if endpoint == DirectPhoneProfile.deepSeekEndpoint && model.isEmpty {
                                model = "deepseek-flash"
                            }
                        }
                        if let endpoint {
                            Text(verbatim: endpoint).font(.footnote.monospaced()).foregroundStyle(.secondary)
                        }
                        TextField("模型名", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField(board.externalModel?.endpoint == endpoint && endpoint != nil
                                    ? String(localized: "新密钥（留空则保留）") : String(localized: "API 密钥"), text: $secret)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(String(localized: "测试连接")) { confirmTest = true }.disabled(draft == nil)
                        Button("保存外部模型") { save(draft) }.disabled(draft == nil || board.runningID != nil)
                    } footer: {
                        Text("测试只发送合成内容和此服务的密钥。保存不会上传聊天；每条规则都需另行授权。更换设置后，已授权规则需重新确认。")
                    }
                    .disabled(testing)
                } else {
                    LabeledContent(String(localized: "外部模型"), value: String(localized: "当前构建未提供接收地址"))
                }
                if workspace.summaryModelURLs.contains(DirectPhoneProfile.deepSeekEndpoint) { importSection }
                if let current = board.externalModel {
                    Section("已保存") {
                        LabeledContent("模型", value: current.model)
                        Text(verbatim: current.endpoint).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Button(String(localized: "停用并移除密钥"), role: .destructive) { confirmStop = true }
                            .disabled(testing || board.runningID != nil)
                    }
                }
                if testing { ProgressView("正在测试…") }
                if let feedback { Text(verbatim: feedback).foregroundStyle(.secondary) }
            } else {
                ContentUnavailableView("模型设置不可用", systemImage: "lock")
            }
        }
        .navigationTitle("摘要模型")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !loaded {
                loaded = true
                if let saved = board.externalModel {
                    if workspace.summaryModelURLs.contains(saved.endpoint) { endpoint = saved.endpoint }
                    model = saved.model
                }
            }
        }
        .onChange(of: permitted()) {
            if !permitted() {
                secret = ""; importedForDeepSeek = false; confirmTest = false; confirmStop = false; feedback = nil
            }
        }
        .fileImporter(isPresented: $choosingChatlogModel, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { readChatlogModel(url) }
        }
        .onChange(of: scene) { _, phase in if phase == .background { clearModelImport(); secret = ""; importedForDeepSeek = false } }
        .onChange(of: workspace.connectedInboxLease(store: store)) { _, _ in clearModelImport() }
        .onDisappear { clearModelImport(); secret = ""; importedForDeepSeek = false }
        .confirmationDialog("测试外部模型？", isPresented: $confirmTest, titleVisibility: .visible, presenting: draft) { config in
            Button("发送合成测试") { test(config) }
            Button("取消", role: .cancel) {}
        } message: { config in
            Text(verbatim: String(localized: "summary.external.test", defaultValue: "将密钥和合成测试发给下列接收地址，不包含聊天内容。\n\(config.endpoint)"))
        }
        .alert("停用外部模型？", isPresented: $confirmStop) {
            Button("移除密钥", role: .destructive) { save(nil) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("使用外部模型的规则会停止生成，直到你改用本机模型或重新授权。")
        }
    }

    private var importSection: some View {
        Section("从 Chatlog 导入 DeepSeek") {
            Button {
                guard permitted(), !testing, let lease = workspace.shortcutDraftScope(store: store) else { return }
                clearModelImport()
                modelImportLease = lease
                choosingChatlogModel = true
            } label: { Label("选择 DeepSeek 配置 JSON", systemImage: "square.and.arrow.down") }
            .disabled(testing || modelImportTask != nil)
            if modelImportTask != nil { ProgressView("正在读取模型设置…") }
            Text("仅填入 DeepSeek 模型名和密钥。不导入文件中的地址，也不自动保存、测试或启用规则。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readChatlogModel(_ url: URL) {
        guard let lease = modelImportLease, workspace.connectedInboxLease(store: store) == lease,
              scene != .background, modelImportTask == nil, !testing else { return }
        let id = modelImportGeneration
        modelImportTask = Task {
            defer { if modelImportGeneration == id { modelImportTask = nil; modelImportLease = nil } }
            do {
                let imported = try await ChatlogAutomationImport.open(url) { try ChatlogAutomationImport.deepSeek($0) }
                guard modelImportGeneration == id, !Task.isCancelled, scene != .background,
                      workspace.connectedInboxLease(store: store) == lease,
                      workspace.summaryModelURLs.contains(DirectPhoneProfile.deepSeekEndpoint) else { return }
                endpoint = DirectPhoneProfile.deepSeekEndpoint
                model = imported.model
                importedForDeepSeek = true
                secret = imported.key
                feedback = String(localized: "已填入 DeepSeek 设置。请核对并手动保存。")
            } catch {
                if modelImportGeneration == id, !Task.isCancelled {
                    feedback = (error as? ChatlogImportError ?? .invalidFile).message
                }
            }
        }
    }

    private func clearModelImport() {
        modelImportGeneration = UUID()
        modelImportTask?.cancel()
        modelImportTask = nil
        modelImportLease = nil
    }

    private func save(_ config: SummaryModelConfiguration?) {
        guard permitted(), !testing else { return }
        do {
            try board.configureExternalModel(config, store: store, approved: workspace.summaryModelURLs)
            secret = ""
            importedForDeepSeek = false
            feedback = config == nil ? String(localized: "外部模型已停用。") : String(localized: "设置已保存。请在摘要规则中授权。")
        } catch { feedback = (error as? SummaryModelIssue ?? .storage).title }
    }

    private func test(_ config: SummaryModelConfiguration) {
        guard permitted(), !testing, let current = draft, current.endpoint == config.endpoint,
              current.model == config.model, current.key == config.key,
              let scope = workspace.cloudSummaryScope(store: store) else { return }
        let start = ContinuousClock().now
        testing = true
        feedback = nil
        Task {
            defer { testing = false }
            do {
                _ = try await workspace.completeSummary(config, prompt: nil, store: store, scope: scope)
                guard permitted() else { return }
                let parts = start.duration(to: ContinuousClock().now).components
                let ms = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
                feedback = String(localized: "summary.external.latency", defaultValue: "连接成功 · \(ms) 毫秒")
            } catch {
                if permitted() { feedback = (error as? SummaryModelIssue ?? .unavailable).title }
            }
        }
    }
}
#endif
