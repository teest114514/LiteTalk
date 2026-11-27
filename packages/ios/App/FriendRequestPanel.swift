import SwiftUI

@MainActor
struct FriendRequestPanel: View {
    let workspace: NativeWorkspace
    let store: DemoStore

    @Environment(\.scenePhase) private var scene
    @State private var wxID = ""
    @State private var match: FriendDiscovery?
    @State private var greeting = ""
    @State private var privacy = FriendPrivacy()
    @State private var recent: [FriendRequestJournal.Record] = []
    @State private var note: String?
    @State private var searching = false
    @State private var submitting = false
    @State private var confirm = false
    @State private var draft: Draft?
    @State private var searchTask: Task<Void, Never>?
    @State private var generation = UUID()

    init(workspace: NativeWorkspace, store: DemoStore, initialQuery: String = "") {
        self.workspace = workspace
        self.store = store
        _wxID = State(initialValue: FriendDiscovery.validQuery(initialQuery) ? initialQuery : "")
    }

    private struct Draft {
        let match: FriendDiscovery
        let greeting: String
        let privacy: FriendPrivacy
    }

    private var allowed: Bool { workspace.phase == .connected && workspace.inbox === store }
    private var query: String { wxID.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Group {
            if allowed {
                Form {
                    sectionSearch
                    if let match { sectionMatch(match) }
                    if let note {
                        Section {
                            Text(verbatim: note).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if !recent.isEmpty {
                        Section("本机发送记录") {
                            ForEach(recent.prefix(24)) { record in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: record.peer).font(.subheadline.weight(.semibold))
                                    Text(record.outcome.title).font(.footnote)
                                        .foregroundStyle(record.outcome == .needsReview || record.outcome == .submitting ? .orange : .secondary)
                                    Text(record.date, format: .dateTime.month().day().hour().minute())
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock", description: Text("重新连接后可查找好友。"))
            }
        }
        .navigationTitle("添加好友")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { updateHistory() }
        .onDisappear(perform: clearSelection)
        .onChange(of: scene) { _, phase in
            if phase == .background {
                clearSelection()
                recent = []
                greeting = ""
                privacy = .init()
            } else if phase == .active {
                updateHistory()
            }
        }
        .onChange(of: wxID) {
            clearSelection()
            note = nil
        }
        .confirmationDialog("发送好友申请？", isPresented: $confirm, titleVisibility: .visible, presenting: draft) { frozen in
            Button("确认发送") { send(frozen) }
            Button(String(localized: "取消"), role: .cancel) { draft = nil }
        } message: { frozen in
            Text(String(localized: "friends.request.send", defaultValue: "申请将发给「\(frozen.match.peer)」。微信接受申请不代表对方已经同意。"))
        }
    }

    private var sectionSearch: some View {
        Section {
            TextField("输入对方的微信号", text: $wxID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .submitLabel(.search)
                .disabled(submitting)
                .onSubmit(search)
            Button(action: search) {
                if searching { ProgressView("正在查找…") }
                else { Label("查找微信号", systemImage: "magnifyingglass") }
            }
            .disabled(!FriendDiscovery.validQuery(query) || searching || submitting)
        } footer: {
            Text("只查找输入的微信号，不会发送申请或读取手机通讯录。")
        }
    }

    @ViewBuilder
    private func sectionMatch(_ match: FriendDiscovery) -> some View {
        Section("微信返回的匹配账号") {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: match.peer).font(.body.weight(.semibold)).textSelection(.enabled)
                    Text(String(localized: "friends.request.searched", defaultValue: "查找：\(match.query)")).font(.caption).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "person.crop.circle.fill").font(.title2).foregroundStyle(.teal)
            }
            if let previous = recent.first(where: { $0.key == FriendDiscovery.targetKey(match.peer) }),
               previous.outcome.blocksAnotherRequest {
                Text(previous.outcome.title).font(.footnote).foregroundStyle(.secondary)
            } else if match.reference == nil {
                Text("这个结果目前不能发送好友申请。").font(.footnote).foregroundStyle(.secondary)
            } else {
                TextField("验证消息（可选）", text: $greeting)
                DisclosureGroup("朋友圈权限（可选）") {
                    Toggle("仅聊天", isOn: $privacy.chatsOnly)
                    if !privacy.chatsOnly {
                        Toggle("不让对方看我的朋友圈", isOn: $privacy.hideMyPosts)
                        Toggle("不看对方的朋友圈", isOn: $privacy.hideTheirPosts)
                    }
                }
                .onChange(of: privacy.chatsOnly) { _, value in
                    if value { privacy.hideMyPosts = false; privacy.hideTheirPosts = false }
                }
                Button {
                    draft = .init(match: match, greeting: greeting, privacy: privacy)
                    confirm = true
                } label: {
                    Label("检查并发送申请", systemImage: "person.badge.plus")
                        .frame(minHeight: 44)
                }
                .disabled(!FriendDiscovery.validGreeting(greeting) || searching || submitting)
            }
        }
    }

    private func search() {
        let input = query
        guard allowed, scene == .active, FriendDiscovery.validQuery(input), !searching, !submitting else { return }
        clearSelection()
        let request = generation
        note = nil
        searching = true
        searchTask = Task {
            defer {
                if request == generation { searching = false; searchTask = nil }
            }
            do {
                let found = try await workspace.discoverFriend(input)
                guard request == generation, allowed, !Task.isCancelled, input == query else { return }
                updateHistory()
                match = found
            } catch FriendIssue.noUsableMatch {
                if request == generation, !Task.isCancelled { note = String(localized: "微信未返回可用结果。请核对微信号。") }
            } catch {
                if request == generation, !Task.isCancelled { note = String(localized: "暂时无法查找，请稍后手动再试。") }
            }
        }
    }

    private func send(_ frozen: Draft) {
        guard allowed, scene == .active, match == frozen.match, query == frozen.match.query,
              !submitting, FriendDiscovery.validGreeting(frozen.greeting) else { return }
        submitting = true
        draft = nil
        note = String(localized: "正在提交申请…")
        let request = generation
        Task {
            let result = await workspace.submitFriend(frozen.match, greeting: frozen.greeting, privacy: frozen.privacy)
            submitting = false
            guard request == generation, allowed, scene == .active else { return }
            match = nil
            greeting = ""
            privacy = .init()
            note = result == .needsReview ? String(localized: "申请结果待确认。不会自动重发。") : result.title
            updateHistory()
        }
    }

    private func updateHistory() {
        guard allowed, scene == .active else { return }
        do { recent = try workspace.friendRequestHistory() }
        catch {
            recent = []
            note = String(localized: "无法读取本机申请记录。修复本机存储前无法提交新申请。")
        }
    }

    private func clearSelection() {
        generation = UUID()
        searchTask?.cancel()
        searchTask = nil
        searching = false
        match = nil
        draft = nil
        confirm = false
        workspace.forgetFriendDiscovery()
    }
}
