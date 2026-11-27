import SwiftUI

struct GroupCreationPanel<Destination: View>: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @ViewBuilder let openRoom: (Chat) -> Destination

    @Environment(\.scenePhase) private var scene
    @State private var search = ""
    @State private var name = ""
    @State private var picked: Set<String> = []
    @State private var review = false
    @State private var result: GroupCreationResult?

    private var available: Bool { workspace.phase == .connected && workspace.inbox === store }
    private var draft: GroupCreationDraft { .init(members: Array(picked), name: name) }
    private var selected: [Chat] { store.groupCreationCandidates().filter { picked.contains($0.id) } }
    private var canReview: Bool {
        available && scene == .active && !store.creatingGroup && draft.isValid(own: workspace.account) &&
            picked.allSatisfy(store.canMessageIdentity) && !store.isGroupCreationHeld(draft) && result?.status != .created
    }

    var body: some View {
        Group {
            if available {
                List {
                    if let result { outcome(result) }
                    if !store.creatingGroup, !store.unresolvedGroupCreations.isEmpty {
                        Section {
                            ForEach(store.unresolvedGroupCreations) { pending in
                                DisclosureGroup {
                                    ForEach(pending.draft.members, id: \.self) { member in
                                        Text(member).font(.caption).foregroundStyle(.secondary)
                                    }
                                } label: {
                                    LabeledContent(pending.draft.name ?? String(localized: "未命名群聊"),
                                                   value: String(localized: "group.contacts.pending", defaultValue: "\(pending.draft.members.count) 位联系人"))
                                }
                            }
                        } header: {
                            Text("待确认的创建")
                        } footer: {
                            Text("请在微信或同步后的通讯录中核对。相同名单不会再次提交。")
                        }
                    }
                    if store.creatingGroup {
                        Section {
                            ProgressView("正在核对成员和创建群聊…")
                        }
                    } else if result?.status != .created {
                        Section {
                            TextField("群名称（可选）", text: $name)
                                .textInputAutocapitalization(.never)
                        } footer: {
                            if name.utf8.count > 512 { Text("群名称过长。").foregroundStyle(.red) }
                        }
                        Section {
                            let candidates = store.groupCreationCandidates(search)
                            if candidates.isEmpty {
                                ContentUnavailableView(search.isEmpty ? String(localized: "暂无可选联系人") : String(localized: "没有匹配结果"),
                                                       systemImage: "person.2",
                                                       description: Text(search.isEmpty ? String(localized: "请先在通讯录中同步联系人。") : String(localized: "试试其他名称或账号。")))
                            }
                            ForEach(candidates) { chat in
                                Button {
                                    if !picked.insert(chat.id).inserted { picked.remove(chat.id) }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "person.crop.circle.fill")
                                            .font(.title2).foregroundStyle(.tint)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(chat.title).foregroundStyle(.primary)
                                            if chat.title != chat.id {
                                                Text(chat.id).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: picked.contains(chat.id) ? "checkmark.circle.fill" : "circle")
                                            .font(.title3).foregroundStyle(picked.contains(chat.id) ? Color.accentColor : Color.secondary)
                                            .accessibilityHidden(true)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(picked.contains(chat.id) ? .isSelected : [])
                                .disabled(!picked.contains(chat.id) && picked.count >= 40)
                            }
                        } header: {
                            HStack {
                                Text(String(localized: "group.contacts.picking", defaultValue: "选择联系人 · \(picked.count)/40"))
                                Spacer()
                                if !picked.isEmpty { Button("清空") { picked.removeAll() } }
                            }
                        } footer: {
                            Text("至少选 2 位。提交前会向微信核对当前好友关系；不会跳过任何人单独建群。")
                        }
                    }
                }
                .searchable(text: $search, prompt: "搜索联系人")
                .listStyle(.insetGrouped)
                .safeAreaInset(edge: .bottom) {
                    if result?.status != .created && !store.creatingGroup {
                        VStack(spacing: 7) {
                            if store.isGroupCreationHeld(draft) {
                                Text("这份名单的创建结果待确认").font(.caption).foregroundStyle(.secondary)
                            }
                            Button {
                                review = true
                            } label: {
                                Text(String(localized: "group.contacts.review", defaultValue: "核对名单（\(picked.count)）")).fontWeight(.semibold)
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                            .buttonStyle(.borderedProminent)
                            .disabled(!canReview)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.regularMaterial)
                    }
                }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock",
                                       description: Text("重新连接后可创建群聊或核对待确认的记录。"))
            }
        }
        .navigationTitle("新建群聊")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $review) {
            NavigationStack {
                List {
                    Section(String(localized: "群名称")) { Text(draft.name ?? String(localized: "不指定")) }
                    Section {
                        ForEach(selected) { person in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(person.title)
                                if person.title != person.id {
                                    Text(person.id).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text(String(localized: "group.contacts.selected", defaultValue: "选中的联系人 · \(selected.count) 位"))
                    } footer: {
                        Text("创建会向微信提交这份名单。实际成员以群资料为准。")
                    }
                }
                .navigationTitle("确认创建")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "取消")) { review = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建群聊") { submit() }.disabled(!canReview)
                    }
                }
            }
        }
        .onChange(of: scene) { _, phase in
            if phase != .active { review = false }
        }
        .onChange(of: available) { _, active in
            if !active { review = false; picked.removeAll(); name = ""; search = ""; result = nil }
        }
    }

    @ViewBuilder private func outcome(_ receipt: GroupCreationResult) -> some View {
        Section {
            switch receipt.status {
            case .created:
                Label("群聊已创建", systemImage: "checkmark.circle.fill").foregroundStyle(.tint)
                Text("实际入群成员以群资料为准。").font(.footnote).foregroundStyle(.secondary)
                if let room = store.chats.first(where: { $0.id == receipt.roomID }) {
                    NavigationLink { openRoom(room) } label: { Label("打开群聊", systemImage: "bubble.left.and.bubble.right") }
                }
                Button(String(localized: "再建一个群聊")) { result = nil; picked.removeAll(); name = ""; search = "" }
            case .notSubmitted:
                Label("未提交创建。请同步通讯录并核对所选好友。", systemImage: "exclamationmark.circle")
            case .rejected:
                Label("微信未接受此次创建。", systemImage: "exclamationmark.circle")
            case .needsReview:
                Label("结果待确认，不会自动重试。", systemImage: "clock")
            }
        }
    }

    private func submit() {
        guard canReview else { return }
        let confirmed = draft
        review = false
        result = nil
        Task { @MainActor in
            guard available, scene == .active, confirmed == draft else { return }
            let response = await store.createGroup(confirmed, using: workspace)
            if available { result = response }
        }
    }
}
