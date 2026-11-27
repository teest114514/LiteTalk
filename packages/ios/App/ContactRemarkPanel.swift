import SwiftUI

@MainActor
struct ContactRemarkPanel: View {
    let peer: String
    let store: DemoStore
    let workspace: NativeWorkspace

    @Environment(\.scenePhase) private var scene
    @State private var live: ContactRemarkSnapshot?
    @State private var draft = ""
    @State private var confirmation: ProposedChange?
    @State private var confirm = false
    @State private var loading = false
    @State private var saving = false
    @State private var note: String?
    @State private var selection = UUID()
    @State private var readTask: Task<Void, Never>?

    private struct ProposedChange {
        let baseline: ContactRemarkSnapshot
        let desired: String
    }

    private var connected: Bool { workspace.phase == .connected && workspace.inbox === store }

    var body: some View {
        Group {
            if connected {
                Form {
                    Section("联系人") {
                        Label {
                            Text(verbatim: live?.profile.displayName ?? peer)
                                .font(.headline)
                        } icon: {
                            Image(systemName: "person.crop.circle.fill").foregroundStyle(.teal)
                        }
                        Text(verbatim: peer).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let live {
                        Section {
                            LabeledContent("当前备注") {
                                Text(verbatim: live.remark.isEmpty ? String(localized: "无") : live.remark)
                            }
                            if store.contactRemarkAttempt(for: peer) == nil && store.contactPrivacyAttempt(for: peer) == nil {
                                TextField("输入新备注", text: $draft).disabled(saving)
                                Button {
                                    propose(live, draft)
                                } label: {
                                    Label("保存备注", systemImage: "checkmark.circle")
                                        .frame(minHeight: 44)
                                }
                                .disabled(saving || loading || draft == live.remark || draft.isEmpty ||
                                          !ContactRemarkSnapshot.validRemark(draft))
                                if !live.remark.isEmpty {
                                    Button(role: .destructive) {
                                        propose(live, "")
                                    } label: {
                                        Label("清除备注", systemImage: "eraser").frame(minHeight: 44)
                                    }
                                    .disabled(saving || loading)
                                }
                            }
                        } footer: {
                            Text("备注只对你可见。不要在开头或结尾加空格；最多 256 个 UTF-8 字节。")
                        }
                    }
                    Section {
                        if saving {
                            ProgressView("正在核对并保存…")
                        } else if loading {
                            ProgressView("正在读取微信上的备注…")
                        } else {
                            Button { reload() } label: {
                                Label("重新读取备注", systemImage: "arrow.clockwise")
                            }
                        }
                        if let pending = store.contactRemarkAttempt(for: peer), !saving {
                            Text(pending.phase.title).font(.footnote).foregroundStyle(.secondary)
                        }
                        if store.contactPrivacyAttempt(for: peer) != nil {
                            Text("朋友权限修改尚待确认，请先重新读取权限。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let note { Text(verbatim: note).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            } else {
                ContentUnavailableView("账户已断开", systemImage: "lock")
            }
        }
        .navigationTitle("联系人备注")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if live == nil { reload() } }
        .onDisappear(perform: clear)
        .onChange(of: scene) { _, phase in
            if phase == .background { clear() }
            if phase == .active && live == nil { reload() }
        }
        .confirmationDialog("修改微信备注？", isPresented: $confirm, titleVisibility: .visible, presenting: confirmation) { proposed in
            Button(proposed.desired.isEmpty ? String(localized: "确认清除") : String(localized: "确认保存"), role: proposed.desired.isEmpty ? .destructive : nil) {
                submit(proposed)
            }
            Button(String(localized: "取消"), role: .cancel) { confirmation = nil }
        } message: { proposed in
            Text(proposed.desired.isEmpty ? String(localized: "contacts.remark.clear", defaultValue: "清除「\(peer)」的备注。") : String(localized: "contacts.remark.change", defaultValue: "将「\(peer)」的备注改为「\(proposed.desired)」。"))
        }
    }

    private func reload() {
        guard connected, scene == .active, !loading, !saving else { return }
        loading = true
        note = nil
        let id = selection
        let pending = store.contactRemarkAttempt(for: peer)
        readTask = Task {
            defer { if id == selection { loading = false; readTask = nil } }
            do {
                let received = try await workspace.loadContactRemark(peer)
                guard id == selection, connected, !Task.isCancelled else { return }
                live = received
                draft = received.remark
                if pending != nil && store.contactRemarkAttempt(for: peer) == nil {
                    note = ContactRemarkStatus.confirmed.title
                }
            } catch {
                if id == selection, !Task.isCancelled {
                    live = nil
                    note = String(localized: "暂时无法编辑。需要微信返回这位联系人的完整资料。")
                }
            }
        }
    }

    private func propose(_ baseline: ContactRemarkSnapshot, _ desired: String) {
        guard connected, scene == .active, ContactRemarkSnapshot.validRemark(desired),
              !saving, !loading, store.contactRemarkAttempt(for: peer) == nil,
              store.contactPrivacyAttempt(for: peer) == nil else { return }
        confirmation = .init(baseline: baseline, desired: desired)
        confirm = true
    }

    private func submit(_ proposed: ProposedChange) {
        guard connected, scene == .active, live == proposed.baseline, !saving, !loading,
              confirmation?.desired == proposed.desired else { return }
        saving = true
        confirmation = nil
        note = nil
        let id = selection
        Task {
            defer { saving = false }
            guard id == selection, connected, scene == .active else { return }
            let report = await store.updateContactRemark(from: proposed.baseline, desired: proposed.desired, using: workspace)
            guard id == selection, connected, scene == .active else { return }
            if let observed = report.observed {
                live = observed
                draft = report.status == .stale ? proposed.desired : observed.remark
            } else if !report.status.requiresReadback {
                live = nil
            }
            note = report.status.requiresReadback ? nil : report.status.title
        }
    }

    private func clear() {
        selection = UUID()
        readTask?.cancel()
        readTask = nil
        loading = false
        live = nil
        draft = ""
        confirmation = nil
        confirm = false
        note = nil
        workspace.forgetRemarkSelection()
    }
}
