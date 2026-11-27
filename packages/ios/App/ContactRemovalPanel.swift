import SwiftUI

@MainActor
struct ContactRemovalPanel: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.scenePhase) private var scene
    @State private var live: ContactRemovalSnapshot?
    @State private var confirmation: ContactRemovalSnapshot?
    @State private var confirm = false
    @State private var loading = false
    @State private var removing = false
    @State private var note: String?
    @State private var generation = UUID()
    @State private var readJob: Task<Void, Never>?

    private var connected: Bool { workspace.phase == .connected && workspace.inbox === store }
    private var peer: String { chat.id }
    private var hasOtherEdit: Bool {
        store.contactRemarkAttempt(for: peer) != nil || store.contactPrivacyAttempt(for: peer) != nil
    }

    var body: some View {
        Group {
            if connected {
                Form {
                    Section("联系人") {
                        Label(store.currentTitle(chat), systemImage: "person.crop.circle")
                        Text(verbatim: peer).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Section {
                        if store.isContactRemoved(peer) {
                            Label("已移出通讯录", systemImage: "person.crop.circle.badge.minus")
                            Text("会话和已同步的聊天记录仍可查看。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if let pending = store.contactRemovalAttempt(for: peer) {
                            Text(removing ? String(localized: "正在提交…") : pending.phase.title)
                                .foregroundStyle(.secondary)
                            Text("未确认前不会从通讯录移除，也不会自动重试。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if let live {
                            if live.member {
                                Button(role: .destructive) {
                                    confirmation = live
                                    confirm = true
                                } label: {
                                    Label("删除联系人", systemImage: "person.crop.circle.badge.minus")
                                        .frame(minHeight: 44)
                                }
                                .disabled(hasOtherEdit || loading || removing)
                                Text("只解除好友关系，不会清空会话或已同步的聊天记录。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Text("微信显示这位联系人目前不是好友。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        if loading { ProgressView("正在核对好友状态…") }
                        else if removing { ProgressView("正在提交删除…") }
                        else {
                            Button { reload(sync: true) } label: {
                                Label("同步并核对好友状态", systemImage: "arrow.clockwise")
                            }
                        }
                        if hasOtherEdit {
                            Text("这位联系人的备注或权限尚待确认，请先核对相关设置。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock")
            }
        }
        .navigationTitle("好友状态")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if live == nil && !store.isContactRemoved(peer) { reload(sync: false) } }
        .onChange(of: scene) { _, phase in
            if phase == .background { clear() }
            if phase == .active && live == nil && !store.isContactRemoved(peer) { reload(sync: false) }
        }
        .onDisappear(perform: clear)
        .confirmationDialog("删除这位联系人？", isPresented: $confirm, titleVisibility: .visible, presenting: confirmation) { item in
            Button("确认删除", role: .destructive) { submit(item) }
            Button(String(localized: "取消"), role: .cancel) { confirmation = nil }
        } message: { item in
            Text(String(localized: "contacts.remove.confirm", defaultValue: "解除与「\(item.peer)」的好友关系。已同步的聊天记录仍保留。"))
        }
    }

    private func reload(sync: Bool) {
        guard connected, scene == .active, !loading, !removing else { return }
        let id = generation
        let wasPending = store.contactRemovalAttempt(for: peer) != nil
        let wasRemoved = store.isContactRemoved(peer)
        note = nil
        loading = true
        readJob = Task {
            defer { if id == generation { loading = false; readJob = nil } }
            if sync { await workspace.refresh() }
            guard id == generation, connected, !Task.isCancelled else { return }
            if !wasRemoved && store.isContactRemoved(peer) {
                live = nil
                return
            }
            do {
                let observed = try await workspace.loadContactRemoval(peer)
                guard id == generation, connected, !Task.isCancelled else { return }
                live = observed
                if wasPending && store.isContactRemoved(peer) { note = nil }
            } catch {
                if id == generation && !Task.isCancelled && !store.isContactRemoved(peer) {
                    note = String(localized: "微信没有返回可核对的好友资料。")
                }
            }
        }
    }

    private func submit(_ item: ContactRemovalSnapshot) {
        guard connected, scene == .active, !loading, !removing, item == live,
              item == confirmation, !hasOtherEdit else { return }
        let id = generation
        confirmation = nil
        note = nil
        removing = true
        Task {
            defer { removing = false }
            guard id == generation, connected, scene == .active else { return }
            let result = await store.removeContact(from: item, using: workspace)
            guard id == generation, connected, scene == .active else { return }
            if let observed = result.observed { live = observed }
            else if !result.status.requiresReadback { live = nil }
            note = result.status.requiresReadback || result.status == .confirmed ? nil : result.status.title
        }
    }

    private func clear() {
        generation = UUID()
        readJob?.cancel()
        readJob = nil
        loading = false
        live = nil
        confirmation = nil
        confirm = false
        note = nil
        workspace.forgetRemovalSelection()
    }
}
