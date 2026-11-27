import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct KeywordForwardingPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var loaded = false
    @State private var enabled = false
    @State private var everyMessage = false
    @State private var keywords = ""
    @State private var sources: Set<String> = []
    @State private var targets: Set<String> = []
    @State private var webhookURL: String?
    @State private var confirmingProbe = false
    @State private var probeURL: String?
    @State private var probing = false
    @State private var probeResult: KeywordWebhookPhase?
    @State private var recipientTest: KeywordForwardTest?
    @State private var recipientTestLease: UUID?
    @State private var confirmingRecipientTest = false
    @State private var recipientTestTask: Task<Void, Never>?
    @State private var recipientTestResult: DeliveryPhase?
    @State private var proposal: KeywordForwardRule?
    @State private var confirm = false
    @State private var failure = false
    @State private var chooseImport = false
    @State private var importLease: UUID?
    @State private var importTask: Task<Void, Never>?
    @State private var imported: ChatlogAutomationImport.KeywordDraft?
    @State private var importNote: String?
    @State private var importGeneration = UUID()

    private var available: Bool {
        scene == .active && workspace.phase == .connected && workspace.inbox === store && store.hasOpenLiveInbox
    }

    private func rule(at date: Date?) -> KeywordForwardRule? {
        guard let words = KeywordForwardRule.words(in: keywords) else { return nil }
        let value = KeywordForwardRule(revision: UUID(), enabledAt: date, forwardAll: everyMessage,
                                       words: words, sources: sources.sorted(), targets: targets.sorted(), webhookURL: webhookURL,
                                       webhookApproval: webhookURL == nil ? nil : workspace.keywordWebhookApproval)
        guard value.valid(account: workspace.account),
              webhookURL.map(workspace.keywordWebhookURLs.contains) ?? true,
              date == nil || (value.sources + value.targets).allSatisfy(store.canReadLocalThread) else { return nil }
        return value
    }

    var body: some View {
        Group {
            if available {
                Form {
                    Section {
                        LabeledContent(String(localized: "当前规则"), value: store.snapshot.keywordForwardRule?.enabledAt == nil ? String(localized: "已暂停") : String(localized: "前台自动转发"))
                        Toggle("启用转发", isOn: $enabled)
                        if store.snapshot.keywordForwardRule?.enabledAt != nil {
                            Button("立即暂停当前规则", role: .destructive, action: pause)
                        }
                    } footer: {
                        Text("只在小而美打开且微信已连接时处理实时来信，不转发旧消息。")
                    }
                    Section {
                        Toggle("所有实时新消息", isOn: $everyMessage)
                        if !everyMessage {
                            TextField("关键词，用逗号分开", text: $keywords, axis: .vertical)
                            NavigationLink {
                                LocalConversationScopePicker(title: String(localized: "来源会话"), store: store, workspace: workspace,
                                                                 picks: $sources, maximum: KeywordForwardRule.maxSources)
                            } label: {
                                LabeledContent(String(localized: "按会话匹配"), value: sources.isEmpty ? String(localized: "未选") : String(localized: "automation.count", defaultValue: "\(sources.count) 个"))
                            }
                        }
                    } header: {
                        Text("触发条件")
                    } footer: {
                        Text("未开启「所有实时新消息」时，来源会话或任一关键词命中即可触发。")
                    }
                    Section {
                        NavigationLink {
                            LocalConversationScopePicker(title: String(localized: "转发收件人"), store: store, workspace: workspace,
                                                             picks: $targets, maximum: KeywordForwardRule.maxTargets)
                        } label: {
                            LabeledContent(String(localized: "选择收件人"), value: targets.isEmpty ? String(localized: "未选") : String(localized: "automation.count", defaultValue: "\(targets.count) 个"))
                        }
                        let selected = Dictionary(uniqueKeysWithValues: store.directoryMatches(includeFileTransfer: true).filter {
                            targets.contains($0.id)
                        }.map { ($0.id, $0) })
                        ForEach(targets.sorted(), id: \.self) { id in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: selected[id].map(store.currentTitle) ?? String(localized: "收件人不可用"))
                                Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        recipientTestControls
                    } header: {
                        Text("转发到微信")
                    } footer: {
                        Text("发送的是来源会话名和最多 240 个字符的摘要，不含附件。结果在「本机任务」中查看；不自动重试。")
                    }
                    webhookSection
                    Section {
                        NavigationLink {
                            KeywordDeliveryHistoryPanel(store: store, workspace: workspace)
                        } label: {
                            Label("关键词投递记录", systemImage: "list.bullet.rectangle")
                        }
                    }
                    importSection
                    Section {
                        Button(String(localized: "保存规则"), action: saveDraft).disabled(rule(at: enabled ? .now : nil) == nil)
                    }
                }
            } else {
                ContentUnavailableView("规则不可编辑", systemImage: "lock",
                                       description: Text("连接当前账号后再试。"))
            }
        }
        .navigationTitle("关键词转发")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            guard let current = store.snapshot.keywordForwardRule else { return }
            enabled = current.enabledAt != nil
            everyMessage = current.forwardAll
            keywords = current.words.joined(separator: "，")
            sources = Set(current.sources)
            targets = Set(current.targets)
            webhookURL = current.webhookURL.flatMap { workspace.keywordWebhookURLs.contains($0) ? $0 : nil }
        }
        .onChange(of: available) {
            if !available { proposal = nil; confirm = false; confirmingProbe = false; probeURL = nil; probeResult = nil }
        }
        .fileImporter(isPresented: $chooseImport, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { readImport(url) }
        }
        .onChange(of: scene) { _, phase in if phase == .background { clearImport() } }
        .onChange(of: workspace.connectedInboxLease(store: store)) { _, _ in clearImport(); clearRecipientTest() }
        .onChange(of: scene) { _, phase in if phase == .background { clearRecipientTest() } }
        .onDisappear { clearImport(); clearRecipientTest() }
        .confirmationDialog("确认启用前台自动转发？", isPresented: $confirm, titleVisibility: .visible,
                            presenting: proposal) { value in
            Button("启用并分享摘要", role: .destructive) {
                proposal = nil
                save(value.activated(at: .now))
            }
            Button(String(localized: "取消"), role: .cancel) { proposal = nil }
        } message: { value in
            Text(consentMessage(value))
        }
        .alert("未保存关键词规则", isPresented: $failure) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查连接、收件人、Webhook 地址和本机存储。现有规则没有改变。")
        }
    }

    @ViewBuilder
    private var recipientTestControls: some View {
        let recipients = store.keywordTestRecipients
        if !recipients.isEmpty {
            Menu {
                ForEach(recipients, id: \.self) { recipient in
                    Button {
                        guard available, let lease = workspace.summaryDeliveryScope(store: store),
                              let review = store.reviewKeywordTest(to: recipient) else { return }
                        recipientTestLease = lease
                        recipientTest = review
                        recipientTestResult = nil
                        confirmingRecipientTest = true
                    } label: { Text(verbatim: store.localConversationDisplayName(recipient) + " · " + recipient) }
                }
            } label: {
                Label("测试已保存的微信收件人", systemImage: "paperplane")
            }
            .disabled(recipientTestTask != nil || workspace.summaryDeliveryScope(store: store) == nil)
            .confirmationDialog("发送微信测试消息？", isPresented: $confirmingRecipientTest,
                                titleVisibility: .visible, presenting: recipientTest) { review in
                Button("确认发送一条") { sendRecipientTest(review) }
                Button("取消", role: .cancel) { clearRecipientTest() }
            } message: { review in
                Text(verbatim: String(localized: "automation.forward.test", defaultValue: "仅发送给 \(review.recipient)。\n\n\(KeywordForwardTest.body)"))
            }
            if recipientTestTask != nil { ProgressView("正在提交微信测试…") }
            if let recipientTestResult { LabeledContent("微信测试结果", value: recipientTestResult.title) }
        }
    }

    private func sendRecipientTest(_ review: KeywordForwardTest) {
        guard available, recipientTest == review, let lease = recipientTestLease,
              workspace.summaryDeliveryScope(store: store) == lease, recipientTestTask == nil else { return }
        recipientTest = nil
        recipientTestLease = nil
        recipientTestTask = Task {
            let result = await workspace.testKeywordRecipient(review, scope: lease, in: store)
            guard !Task.isCancelled else { return }
            recipientTestTask = nil
            if available && workspace.connectedInboxLease(store: store) == lease { recipientTestResult = result ?? .notSubmitted }
        }
    }

    private func clearRecipientTest() {
        recipientTestTask?.cancel()
        recipientTestTask = nil
        recipientTest = nil
        recipientTestLease = nil
        recipientTestResult = nil
        confirmingRecipientTest = false
    }

    private var importSection: some View {
        Section("从 Chatlog 导入") {
            Button {
                guard available, let lease = workspace.shortcutDraftScope(store: store) else { return }
                clearImport()
                importLease = lease
                chooseImport = true
            } label: { Label("选择 chatlog.json", systemImage: "square.and.arrow.down") }
            .disabled(importTask != nil)
            if importTask != nil { ProgressView("正在读取当前账号的设置…") }
            if let imported {
                LabeledContent(String(localized: "规则"), value: imported.forwardAll ? String(localized: "所有新来信") :
                    String(localized: "automation.forward.import.matches", defaultValue: "\(imported.words.count) 个关键词 · \(imported.sources.count) 个来源"))
                LabeledContent(String(localized: "微信收件人"), value: String(localized: "automation.count", defaultValue: "\(imported.targets.count) 个"))
                if imported.webhookURL != nil { Label("包含已配置的 Webhook", systemImage: "link") }
                if imported.skippedWebhook {
                    Text("未导入未经本机批准的 Webhook。").font(.footnote).foregroundStyle(.secondary)
                }
                if imported.skippedOptions {
                    Text("上下文条数或其他不支持的投递选项不会导入。").font(.footnote).foregroundStyle(.secondary)
                }
                Button("填入转发表单") { adopt(imported) }
            }
            if let importNote { Text(importNote).font(.footnote).foregroundStyle(.secondary) }
            Text("只读取当前账号的规则，不导入数据库密钥、历史消息或账号凭据。填入后不会保存或启用。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readImport(_ url: URL) {
        guard let lease = importLease, workspace.connectedInboxLease(store: store) == lease,
              scene != .background, importTask == nil else { return }
        let account = workspace.account, webhooks = workspace.keywordWebhookURLs, id = importGeneration
        importTask = Task {
            defer { if importGeneration == id { importTask = nil } }
            do {
                let draft = try await ChatlogAutomationImport.open(url) {
                    try ChatlogAutomationImport.keyword($0, account: account, approvedWebhooks: webhooks)
                }
                if importGeneration == id, !Task.isCancelled, scene != .background,
                   workspace.connectedInboxLease(store: store) == lease { imported = draft }
            } catch {
                if importGeneration == id, !Task.isCancelled {
                    importNote = (error as? ChatlogImportError ?? .invalidFile).message
                }
            }
        }
    }

    private func adopt(_ draft: ChatlogAutomationImport.KeywordDraft) {
        guard available, imported == draft, workspace.shortcutDraftScope(store: store) == importLease else { return }
        enabled = false
        everyMessage = draft.forwardAll
        keywords = draft.words.joined(separator: "，")
        sources = Set(draft.sources)
        targets = Set(draft.targets)
        webhookURL = draft.webhookURL.flatMap { workspace.keywordWebhookURLs.contains($0) ? $0 : nil }
        clearImport()
        importNote = String(localized: "已填入表单。请核对收件人和地址；现有规则尚未改变。")
    }

    private func clearImport() {
        importGeneration = UUID()
        importTask?.cancel()
        importTask = nil
        imported = nil
        importLease = nil
        importNote = nil
    }

    private var webhookSection: some View {
        Section {
            if let stored = store.snapshot.keywordForwardRule, stored.enabledAt != nil, let url = stored.webhookURL,
               !stored.permitsWebhook(url, approvedURLs: workspace.keywordWebhookURLs, approval: workspace.keywordWebhookApproval) {
                Label("Webhook 已暂停，保存规则并重新确认后才会投递。", systemImage: "pause.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if workspace.keywordWebhookURLs.isEmpty {
                LabeledContent(String(localized: "接收地址"), value: workspace.isPhoneDirectSetup ? String(localized: "可在设置中配置") : String(localized: "当前构建未配置"))
            } else {
                Picker("接收地址", selection: $webhookURL) {
                    Text(String(localized: "关闭")).tag(nil as String?)
                    ForEach(workspace.keywordWebhookURLs, id: \.self) { url in
                        Text(verbatim: url).tag(url as String?)
                    }
                }
                .disabled(probing)
                if let url = webhookURL {
                    Text(verbatim: url).font(.footnote.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button {
                        probeResult = nil
                        probeURL = url
                        confirmingProbe = true
                    } label: {
                        if probing { ProgressView("测试接收端…") }
                        else { Label("发送测试事件", systemImage: "dot.radiowaves.left.and.right") }
                    }
                    .disabled(probing)
                    .confirmationDialog("发送 Webhook 测试事件？", isPresented: $confirmingProbe,
                                        titleVisibility: .visible, presenting: probeURL) { target in
                        Button("发送测试事件") { probe(target) }
                        Button(String(localized: "取消"), role: .cancel) { probeURL = nil }
                    } message: { target in
                        Text(verbatim: String(localized: "automation.webhook.test", defaultValue: "仅向下列地址发送合成测试事件，不含聊天内容或账号资料。\n\(target)"))
                    }
                    if let probeResult { LabeledContent("测试结果", value: probeResult.title) }
                }
            }
        } header: {
            Text("Webhook")
        } footer: {
            Text("可单独使用或与微信转发并用。外部接收端会收到最多 240 个字符的摘要和事件标识，不含附件。不会自动重试。")
        }
        .onChange(of: webhookURL) { probeResult = nil }
    }

    private func consentMessage(_ rule: KeywordForwardRule) -> String {
        var sections = [
            rule.forwardAll
                ? String(localized: "automation.forward.scope.all", defaultValue: "所有实时新来信会自动分享。")
                : String(localized: "automation.forward.scope.matched", defaultValue: "符合所选条件的实时新来信会自动分享。")
        ]
        if !rule.targets.isEmpty {
            let recipients = rule.targets.joined(separator: "\n")
            sections.append(String(localized: "automation.forward.scope.recipients", defaultValue: "微信收件人：\n\(recipients)"))
        }
        if let url = rule.webhookURL {
            sections.append(String(localized: "automation.forward.scope.webhook",
                                   defaultValue: "外部接收地址：\n\(url)\n发送内容：消息摘要、命中条件、账号、来源会话、发送者（若已确认）、消息标识和时间。"))
        }
        return sections.joined(separator: "\n\n")
    }

    private func probe(_ url: String) {
        guard available, !probing, webhookURL == url, probeURL == url else { return }
        probeURL = nil
        probing = true
        Task {
            let result = await workspace.testKeywordWebhook(url, in: store)
            probing = false
            if available && webhookURL == url { probeResult = result }
        }
    }

    private func saveDraft() {
        guard available, let proposed = rule(at: enabled ? .now : nil) else { return }
        if enabled { proposal = proposed; confirm = true }
        else { save(proposed) }
    }

    private func save(_ value: KeywordForwardRule) {
        guard available else { return }
        failure = !store.setKeywordForwardRule(value)
    }

    private func pause() {
        guard available, let current = store.snapshot.keywordForwardRule else { return }
        let paused = KeywordForwardRule(revision: UUID(), enabledAt: nil, forwardAll: current.forwardAll,
                                        words: current.words, sources: current.sources, targets: current.targets,
                                        webhookURL: current.webhookURL, webhookApproval: current.webhookApproval)
        if store.setKeywordForwardRule(paused) { enabled = false }
        else { failure = true }
    }
}

@MainActor
private struct KeywordDeliveryHistoryPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var accountLease: UUID?
    @State private var query = ""
    @State private var channel: KeywordDeliveryRecord.Channel?
    @State private var state: KeywordDeliveryRecord.State?
    @State private var limit = 40

    private var available: Bool {
        guard let accountLease, scene == .active else { return false }
        return workspace.connectedInboxLease(store: store) == accountLease
    }

    var body: some View {
        Group {
            if available {
                let records = store.keywordDeliveryHistory(channel: channel, state: state, query: query)
                List {
                    Section {
                        Picker("通道", selection: $channel) {
                            Text(String(localized: "全部")).tag(nil as KeywordDeliveryRecord.Channel?)
                            ForEach(KeywordDeliveryRecord.Channel.allCases) { option in
                                Text(option.title).tag(Optional(option))
                            }
                        }
                        .pickerStyle(.segmented)
                        Picker("结果", selection: $state) {
                            Text(String(localized: "全部")).tag(nil as KeywordDeliveryRecord.State?)
                            ForEach(KeywordDeliveryRecord.State.allCases) { option in
                                Text(option.title).tag(Optional(option))
                            }
                        }
                    } footer: {
                        Text("查看最多 200 条本机投递记录。接收端接受不等于收件人已读；结果待确认的记录不会自动重试。")
                    }
                    Section("投递记录") {
                        if records.isEmpty {
                            ContentUnavailableView("没有匹配的投递记录", systemImage: "list.bullet.rectangle")
                        }
                        ForEach(records.prefix(limit)) { record in
                            NavigationLink { detail(record) } label: { card(record) }
                        }
                        if records.count > limit { Button("显示更早的投递") { limit += 40 } }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: "搜索来源、目标或命中条件")
            } else {
                ContentUnavailableView("投递记录不可查看", systemImage: "lock",
                                       description: Text("请连接当前账号后重新打开。"))
            }
        }
        .navigationTitle("关键词投递记录")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if accountLease == nil { accountLease = workspace.connectedInboxLease(store: store) }
        }
        .onChange(of: query) { limit = 40 }
        .onChange(of: channel) { limit = 40 }
        .onChange(of: state) { limit = 40 }
    }

    private func status(_ record: KeywordDeliveryRecord) -> String {
        if record.channel == .wechat {
            if record.state == .accepted { return String(localized: "微信已接受") }
            if record.state == .rejected { return String(localized: "微信拒绝") }
        }
        return record.state.title
    }

    private func destination(_ record: KeywordDeliveryRecord) -> String {
        record.channel == .wechat ? store.localConversationDisplayName(record.target) : record.target
    }

    private func origin(_ record: KeywordDeliveryRecord) -> String {
        if record.isTest { return String(localized: "手动通道测试") }
        return record.origin.map { store.localConversationDisplayName($0.threadID) } ?? String(localized: "来源不可用")
    }

    private func card(_ record: KeywordDeliveryRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(record.channel.title + " · " + status(record), systemImage: record.channel.icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(record.state == .needsReview ? Color.orange : AppPalette.accent)
            Text(verbatim: origin(record)).font(.subheadline).foregroundStyle(.primary)
            Text(verbatim: String(localized: "automation.delivery.destination", defaultValue: "目标：\(destination(record))"))
                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            Text(record.attemptedAt, format: .dateTime.month().day().hour().minute())
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func detail(_ selection: KeywordDeliveryRecord) -> some View {
        if available, let record = store.keywordDeliveryRecord(selection.id) {
            List {
                Section("投递") {
                    LabeledContent("通道", value: record.channel.title)
                    LabeledContent("结果", value: status(record))
                    LabeledContent("时间") {
                        Text(record.attemptedAt, format: .dateTime.year().month().day().hour().minute().second())
                    }
                    LabeledContent("目标") { Text(verbatim: record.target).textSelection(.enabled) }
                }
                Section("来源") {
                    Text(verbatim: origin(record))
                    if let matched = record.matched {
                        LabeledContent("命中条件") {
                            Text(verbatim: matched == "forward_all" ? String(localized: "所有实时新消息") : matched)
                        }
                    }
                    if let key = record.origin, let preview = store.keywordDeliverySourcePreview(key) {
                        Text("当前本机原文摘要").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: preview)
                    } else if record.isTest {
                        Text("仅发送固定测试文字，不含聊天摘要。").foregroundStyle(.secondary)
                    } else {
                        Text("原消息已撤回、未保留或当前不可查看。").foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("投递详情")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("此投递记录不可查看", systemImage: "lock")
        }
    }
}

@MainActor
struct LocalConversationScopePicker: View {
    let title: String
    let store: DemoStore
    let workspace: NativeWorkspace
    @Binding var picks: Set<String>
    let maximum: Int
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 40
    @State private var scope: ConversationPickerScope = .all

    private var available: Bool {
        scene == .active && workspace.inbox === store && workspace.phase == .connected && store.hasOpenLiveInbox
    }

    var body: some View {
        Group {
            if available {
                List {
                    if !picks.isEmpty { selection }
                    Section {
                        Picker("会话类型", selection: $scope) {
                            Text("全部").tag(ConversationPickerScope.all)
                            Text("非群聊").tag(ConversationPickerScope.nonGroup)
                            Text("群聊").tag(ConversationPickerScope.groups)
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                    }
                    let matches = store.pickableConversations(query, scope: scope, excluding: picks)
                    Section {
                        ForEach(matches.prefix(limit)) { chat in
                            Button {
                                guard available, picks.count < maximum, scope.includes(chat),
                                      store.canReadLocalThread(chat.id) else { return }
                                picks.insert(chat.id)
                            } label: {
                                peerRow(store.currentTitle(chat), id: chat.id, details: store.pickerSecondaryNames(for: chat),
                                        actionIcon: "plus.circle")
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("加入所选会话")
                            .disabled(picks.count >= maximum)
                        }
                        if matches.count > limit { Button("查看更多") { limit += 40 } }
                        if matches.isEmpty {
                            ContentUnavailableView(PeerSearchQuery(query).isEmpty ? String(localized: "暂无其他可选会话") : String(localized: "没有其他匹配会话"),
                                                   systemImage: "magnifyingglass")
                        }
                    } header: {
                        Text("可选会话")
                    } footer: {
                        if picks.count >= maximum { Text("已达上限。先移除一个已选会话，再添加其他会话。") }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $query, prompt: "备注、昵称、群名或账号")
            } else {
                ContentUnavailableView("账号已断开", systemImage: "lock",
                                       description: Text("重新连接当前账号后可继续选择。"))
            }
        }
        .navigationTitle(title)
        .onChange(of: query) { limit = 40 }
        .onChange(of: scope) { limit = 40 }
        .onChange(of: available) {
            if !available { query = ""; scope = .all; limit = 40 }
        }
    }

    private var selection: some View {
        Section {
            ForEach(picks.sorted(), id: \.self) { id in
                Button {
                    guard available else { return }
                    picks.remove(id)
                } label: {
                    let name = store.canReadLocalThread(id) ? store.localConversationDisplayName(id) : String(localized: "此会话已不可用")
                    peerRow(name, id: id, details: [], actionIcon: "minus.circle")
                }
                .buttonStyle(.plain)
                .accessibilityHint("从所选会话移除")
            }
        } header: {
            HStack {
                Text(String(localized: "automation.picker.count", defaultValue: "已选 \(picks.count) / \(maximum)"))
                Spacer()
                Button("清空") {
                    guard available else { return }
                    picks.removeAll()
                }
                .accessibilityLabel("清空所选会话")
            }
        } footer: {
            Text("搜索和筛选不会更改已选会话。")
        }
    }

    private func peerRow(_ name: String, id: String, details: [String], actionIcon: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).foregroundStyle(.primary)
                if !details.isEmpty {
                    Text(verbatim: details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                if id != name {
                    Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Image(systemName: actionIcon).font(.title3).foregroundStyle(.tint).accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
