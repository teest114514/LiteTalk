import SwiftUI

@MainActor
struct ThreadPreferencesPanel: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.scenePhase) private var scene
    @State private var fresh: ThreadPreferences?
    @State private var confirmation = false
    @State private var selection: Choice?
    @State private var busy = false
    @State private var note: String?

    private struct Choice {
        let kind: ThreadPreferenceKind
        let value: Bool
        let baseline: ThreadPreferences
        var title: String { kind.action(value) }
    }

    private var available: Bool {
        workspace.phase == .connected && workspace.inbox === store && store.canMessageIdentity(chat.id)
    }
    private var pending: ThreadPreferenceAttempt? { store.pendingThreadPreference(chat.id) }
    private var canEdit: Bool { available && scene == .active && !busy && pending == nil }

    var body: some View {
        Group {
            if available {
                List {
                    Section {
                        HStack(spacing: 12) {
                            Image(systemName: "bubble.left.and.bubble.right.fill").font(.title2)
                                .foregroundStyle(.tint).accessibilityHidden(true)
                                .frame(width: 48, height: 48)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(store.currentTitle(chat)).font(.headline)
                                Text("微信端会话设置").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    if !chat.group, store.isCachedOrdinaryContact(chat.id) {
                        Section {
                            PrivateModePicker(thread: .init(account: workspace.account, peer: chat.id))
                        } header: { Text("本机会话模式") } footer: {
                            Text("仅更改这台 iPhone。切换模式不会删除私密记录或配对。")
                        }
                    }
                    Section {
                        row(.mute)
                        row(.pin)
                    } footer: {
                        Text(fresh == nil ? AppLanguage.text("先读取微信当前设置，再进行更改。") : AppLanguage.text("置顶和免打扰写入微信账号，不只是更改本机显示。"))
                    }
                    if let pending {
                        Section("待核对的更改") {
                            Label(pending.kind.action(pending.value), systemImage: "clock")
                            Text("核对只读取微信端设置，不会重复提交。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Button {
                            Task { await load() }
                        } label: {
                            if busy { ProgressView("正在操作…") }
                            else { Label(pending == nil ? AppLanguage.text("读取当前设置") : AppLanguage.text("核对更改结果"), systemImage: "arrow.clockwise") }
                        }
                        .disabled(busy || scene != .active)
                        if let note { Text(note).foregroundStyle(.secondary).font(.footnote) }
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("会话设置不可用", systemImage: "lock",
                                       description: Text("请连接账户，并确认你仍可使用此会话。"))
            }
        }
        .navigationTitle("聊天设置")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .alert(selection?.title ?? AppLanguage.text("确认更改"), isPresented: $confirmation, presenting: selection) { choice in
            Button("确认" + choice.title) { submit(choice) }
            Button("取消", role: .cancel) {}
        } message: { choice in
            Text(choice.baseline.unfolds(choice.kind, to: choice.value)
                 ? AppLanguage.text("thread.preferences.unfold", defaultValue: "「\(store.currentTitle(chat))」也将从折叠的群聊移出。")
                 : AppLanguage.text("thread.preferences.scope", defaultValue: "仅更改「\(store.currentTitle(chat))」的微信端设置。"))
        }
        .onChange(of: scene) { _, phase in
            if phase != .active {
                confirmation = false; selection = nil; fresh = nil
                workspace.forgetThreadPreferenceSelection()
            }
        }
        .onChange(of: available) { _, connected in
            if !connected { confirmation = false; selection = nil; fresh = nil }
        }
        .onDisappear { workspace.forgetThreadPreferenceSelection() }
    }

    private func row(_ kind: ThreadPreferenceKind) -> some View {
        Button {
            guard canEdit, let fresh, fresh.supports(kind), let value = fresh.value(kind) else { return }
            selection = .init(kind: kind, value: !value, baseline: fresh)
            confirmation = true
        } label: {
            HStack {
                Label(kind.title, systemImage: kind.symbol).foregroundStyle(.primary)
                Spacer()
                if let value = (fresh ?? store.threadPreferences(for: chat.id))?.value(kind) {
                    Image(systemName: value ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(value ? Color.accentColor : Color.secondary).accessibilityHidden(true)
                    Text(value ? AppLanguage.text("已开启") : AppLanguage.text("未开启")).font(.subheadline).foregroundStyle(.secondary)
                } else { Text("未核对").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .disabled(!canEdit || fresh?.supports(kind) != true)
    }

    private func load() async {
        guard !Task.isCancelled, available, scene == .active, !busy else { return }
        let wasPending = pending != nil
        busy = true; fresh = nil; note = nil
        defer { busy = false }
        do {
            let read = try await workspace.loadThreadPreferences(chat.id)
            guard available, scene == .active, !Task.isCancelled else { return }
            fresh = read
            if wasPending && pending == nil { note = AppLanguage.text("已核对：更改已生效。") }
        } catch {
            if available && scene == .active && !Task.isCancelled { note = AppLanguage.text("暂时无法读取微信端会话设置。") }
        }
    }

    private func submit(_ choice: Choice) {
        guard canEdit, fresh == choice.baseline else { return }
        busy = true; note = nil; selection = nil
        Task { @MainActor in
            defer { busy = false }
            guard available, scene == .active, fresh == choice.baseline else { return }
            let result = await store.changeThreadPreference(choice.kind, to: choice.value, from: choice.baseline, using: workspace)
            guard available, scene == .active else { return }
            fresh = result.observed
            switch result.status {
            case .confirmed: note = AppLanguage.text("thread.preferences.verified", defaultValue: "已核对：\(choice.title)已生效。")
            case .stale: note = AppLanguage.text("微信端的会话设置已变化，请重新核对再操作。")
            case .rejected: note = AppLanguage.text("微信未接受此次更改。")
            case .notSubmitted: note = AppLanguage.text("未提交更改，请重新读取当前设置。")
            case .needsReview: note = AppLanguage.text("结果待核对，不会自动重试。")
            }
        }
    }
}


@MainActor
struct PrivateModePicker: View {
    let thread: PrivateThread
    @AppStorage private var privateMode: Bool

    init(thread: PrivateThread) {
        self.thread = thread
        _privateMode = AppStorage(wrappedValue: false, thread.modeKey)
    }

    var body: some View {
        Picker("会话模式", selection: Binding(get: { privateMode || thread.destroyCutoff != nil },
                                               set: { thread.setEnabled($0) })) {
            Text("普通").tag(false)
            Text("隐私").tag(true)
        }
        .pickerStyle(.segmented)
        .disabled(thread.destroyCutoff != nil)
    }
}
