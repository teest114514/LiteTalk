import SwiftUI

@MainActor
struct ContactCardPickerSheet: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    let currentThreadID: String
    let onSelect: (Chat) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var candidates: [Chat] {
        let own = store.snapshot.account
        let all = store.chats.filter { chat in
            !chat.group && !chat.isFileTransfer && chat.id != own &&
                ConversationCategory.peerFamily(chat.id) == 4
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.localizedStandardContains(q) || $0.id.localizedStandardContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if candidates.isEmpty {
                    ContentUnavailableView("没有可选联系人", systemImage: "person.crop.rectangle",
                                           description: Text("请先同步通讯录后再发送名片。"))
                } else {
                    ForEach(candidates) { contact in
                        Button {
                            onSelect(contact)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Avatar(chat: contact, size: 38, store: store, workspace: workspace)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: contact.title).font(.body)
                                    if contact.id != contact.title {
                                        Text(verbatim: contact.id).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .searchable(text: $search, prompt: "搜索联系人")
            .navigationTitle("发送名片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

@MainActor
struct ContactCardAddFriendSheet: View {
    let card: SharedContactCard
    let peer: String
    let messageID: String
    let packet: Data
    let workspace: NativeWorkspace
    let store: DemoStore

    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var submitting = false
    @State private var discovery: FriendDiscovery?
    @State private var greeting = ""
    @State private var privacy = FriendPrivacy()
    @State private var statusText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("名片联系人") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: card.headline).font(.headline)
                        Text(verbatim: card.alias ?? card.username).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if loading {
                    Section { ProgressView("正在准备好友验证…") }
                } else if let discovery, discovery.reference != nil {
                    Section("验证申请") {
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
                            submit(discovery)
                        } label: {
                            if submitting { ProgressView("正在发送…") }
                            else { Label("发送好友申请", systemImage: "person.badge.plus") }
                        }
                        .disabled(submitting || !FriendDiscovery.validGreeting(greeting))
                    }
                }
                if let statusText {
                    Section { Text(verbatim: statusText).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("添加好友")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await prepare() }
        }
    }

    private func prepare() async {
        guard !loading, discovery == nil else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await workspace.prepareCardFriend(peer: peer, messageID: messageID, packet: packet)
            discovery = result
            if result.reference == nil {
                statusText = "该名片暂不支持发送好友申请（可能已发送过或缺少验证凭据）。"
            }
        } catch FriendIssue.noUsableMatch {
            statusText = "该名片暂不支持通过搜索添加（对方可能未开启搜索或缺少验证凭据）。"
        } catch {
            statusText = "暂时无法准备好友验证，请稍后重试。"
        }
    }

    private func submit(_ found: FriendDiscovery) {
        guard !submitting else { return }
        submitting = true
        Task {
            let outcome = await workspace.submitFriend(found, greeting: greeting, privacy: privacy)
            submitting = false
            statusText = outcome.title
        }
    }
}
