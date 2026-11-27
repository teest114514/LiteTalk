import SwiftUI

@MainActor
struct ContactPrivacyPanel: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.scenePhase) private var scene
    @State private var live: ContactPrivacySnapshot?
    @State private var draft = FriendPrivacy()
    @State private var proposed: Change?
    @State private var confirm = false
    @State private var loading = false
    @State private var writing = false
    @State private var note: String?
    @State private var generation = UUID()
    @State private var readJob: Task<Void, Never>?

    private struct Change {
        let baseline: ContactPrivacySnapshot
        let desired: FriendPrivacy

        var differences: String {
            var names: [String] = []
            if desired.chatsOnly != baseline.settings.chatsOnly {
                names.append(desired.chatsOnly ? String(localized: "切换为仅聊天") : String(localized: "恢复聊天、朋友圈等"))
            }
            if desired.hideMyPosts != baseline.settings.hideMyPosts {
                names.append(desired.hideMyPosts ? String(localized: "不让对方看我的朋友圈") : String(localized: "取消不让对方看我的朋友圈"))
            }
            if desired.hideTheirPosts != baseline.settings.hideTheirPosts {
                names.append(desired.hideTheirPosts ? String(localized: "不看对方的朋友圈") : String(localized: "取消不看对方的朋友圈"))
            }
            return ListFormatter.localizedString(byJoining: names)
        }
    }

    private var connected: Bool { workspace.phase == .connected && workspace.inbox === store }
    private var blocked: Bool {
        store.contactPrivacyAttempt(for: chat.id) != nil || store.contactRemarkAttempt(for: chat.id) != nil
    }

    var body: some View {
        Group {
            if connected {
                Form {
                    Section("联系人") {
                        Label(store.currentTitle(chat), systemImage: "person.crop.circle")
                        Text(verbatim: chat.id).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let live {
                        Section("微信上的当前权限") {
                            LabeledContent(String(localized: "范围"), value: live.settings.chatsOnly ? String(localized: "仅聊天") : String(localized: "聊天、朋友圈等"))
                            LabeledContent(String(localized: "不让对方看我的朋友圈"), value: live.settings.hideMyPosts ? String(localized: "已开启") : String(localized: "未开启"))
                            LabeledContent(String(localized: "不看对方的朋友圈"), value: live.settings.hideTheirPosts ? String(localized: "已开启") : String(localized: "未开启"))
                        }
                        if !blocked {
                            Section {
                                Picker("权限范围", selection: $draft.chatsOnly) {
                                    Text("聊天、朋友圈等").tag(false)
                                    Text("仅聊天").tag(true)
                                }
                                Toggle("不让对方看我的朋友圈", isOn: $draft.hideMyPosts)
                                    .disabled(draft.chatsOnly)
                                Toggle("不看对方的朋友圈", isOn: $draft.hideTheirPosts)
                                    .disabled(draft.chatsOnly)
                                Button {
                                    guard connected, scene == .active, !blocked, !writing, !loading else { return }
                                    proposed = .init(baseline: live, desired: draft)
                                    confirm = true
                                } label: {
                                    Label("检查并保存", systemImage: "checkmark.circle")
                                        .frame(minHeight: 44)
                                }
                                .disabled(draft == live.settings)
                            } header: {
                                Text("调整权限")
                            } footer: {
                                Text("切换为仅聊天时，原有的两项朋友圈限制会保留。")
                            }
                            .disabled(writing || loading)
                        }
                    }
                    Section {
                        if writing { ProgressView("正在核对并保存…") }
                        else if loading { ProgressView("正在读取权限…") }
                        else {
                            Button(action: reload) { Label("重新读取权限", systemImage: "arrow.clockwise") }
                        }
                        if let pending = store.contactPrivacyAttempt(for: chat.id), !writing {
                            Text(pending.phase.title).font(.footnote).foregroundStyle(.secondary)
                        }
                        if store.contactRemarkAttempt(for: chat.id) != nil {
                            Text("联系人备注修改尚待确认，请先重新读取备注。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock")
            }
        }
        .navigationTitle("朋友权限")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if live == nil { reload() } }
        .onDisappear(perform: clear)
        .onChange(of: scene) { _, phase in
            if phase == .background { clear() }
            if phase == .active && live == nil { reload() }
        }
        .confirmationDialog("保存朋友权限？", isPresented: $confirm, titleVisibility: .visible, presenting: proposed) { frozen in
            Button("确认保存") { submit(frozen) }
            Button(String(localized: "取消"), role: .cancel) { proposed = nil }
        } message: { frozen in
            Text(String(localized: "contacts.privacy.review", defaultValue: "「\(chat.id)」：\(frozen.differences)"))
        }
    }

    private func reload() {
        guard connected, scene == .active, !writing, !loading else { return }
        let request = generation
        let pending = store.contactPrivacyAttempt(for: chat.id)
        note = nil
        loading = true
        readJob = Task {
            defer { if request == generation { loading = false; readJob = nil } }
            do {
                let result = try await workspace.loadContactPrivacy(chat.id)
                guard connected, request == generation, !Task.isCancelled else { return }
                live = result
                draft = result.settings
                if let pending, store.contactPrivacyAttempt(for: chat.id) == nil {
                    note = (result.settings == pending.desired ? ContactPrivacyStatus.confirmed : .partial).title
                }
            } catch {
                if request == generation, !Task.isCancelled {
                    live = nil
                    note = String(localized: "暂时无法编辑。需要微信返回这位联系人的完整权限。")
                }
            }
        }
    }

    private func submit(_ frozen: Change) {
        guard connected, scene == .active, live == frozen.baseline, proposed?.desired == frozen.desired,
              frozen.desired != frozen.baseline.settings, !writing, !loading, !blocked else { return }
        proposed = nil
        writing = true
        note = nil
        let request = generation
        Task {
            defer { writing = false }
            guard request == generation, connected, scene == .active else { return }
            let result = await store.updateContactPrivacy(from: frozen.baseline, desired: frozen.desired, using: workspace)
            guard request == generation, connected, scene == .active else { return }
            if let observed = result.observed {
                live = observed
                draft = result.status == .stale ? reapply(frozen, to: observed.settings) : observed.settings
            } else if !result.status.requiresReadback {
                live = nil
            }
            note = result.status.requiresReadback ? nil : result.status.title
        }
    }

    private func reapply(_ change: Change, to latest: FriendPrivacy) -> FriendPrivacy {
        var revised = latest
        if change.baseline.settings.chatsOnly != change.desired.chatsOnly { revised.chatsOnly = change.desired.chatsOnly }
        if change.baseline.settings.hideMyPosts != change.desired.hideMyPosts { revised.hideMyPosts = change.desired.hideMyPosts }
        if change.baseline.settings.hideTheirPosts != change.desired.hideTheirPosts { revised.hideTheirPosts = change.desired.hideTheirPosts }
        return revised
    }

    private func clear() {
        generation = UUID()
        readJob?.cancel()
        readJob = nil
        loading = false
        live = nil
        draft = .init()
        proposed = nil
        confirm = false
        note = nil
        workspace.forgetPrivacySelection()
    }
}
