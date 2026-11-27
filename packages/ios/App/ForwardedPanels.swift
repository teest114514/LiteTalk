import SwiftUI

struct ForwardedSelection: Identifiable {
    let id: MessageKey
}

struct ForwardedCardView: View {
    let record: ForwardedRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("合并转发", systemImage: "text.bubble").font(.caption.weight(.semibold)).foregroundStyle(.teal)
            Text(verbatim: record.title ?? String(localized: "聊天记录")).font(.subheadline.weight(.semibold)).lineLimit(2)
            if let summary = record.summary {
                Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 6) {
                Text(record.protectedPacket != nil ? String(localized: "需加载完整记录") : (record.text != nil ? String(localized: "查看聊天记录") : String(localized: "仅有摘要")))
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
        .frame(minWidth: 125, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct ForwardedPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var loading = false
    @State private var failed = false
    @State private var transient: ForwardedText?
    @State private var task: Task<Void, Never>?

    private var allowed: Bool { workspace.map { $0.phase == .connected && $0.inbox === store } ?? true }

    var body: some View {
        NavigationStack {
            Group {
                if allowed, let record = store.forwarded(for: key) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            header(record)
                            if let text = record.text ?? transient {
                                transcript(text)
                            } else if record.protectedPacket != nil, workspace != nil {
                                if loading {
                                    ProgressView("正在加载聊天记录…").frame(maxWidth: .infinity, minHeight: 44)
                                } else {
                                    Button(action: load) {
                                        Label(failed ? String(localized: "重新加载") : String(localized: "加载完整记录"), systemImage: "arrow.down.circle")
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                if failed {
                                    Text("微信未返回完整记录，暂时无法查看。").font(.footnote).foregroundStyle(.secondary)
                                }
                            } else {
                                Label("完整记录不可查看", systemImage: "exclamationmark.circle")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                    }
                } else {
                    ContentUnavailableView("记录不可查看", systemImage: "text.bubble",
                                           description: Text("原消息可能已撤回，或账户已断开。"))
                }
            }
            .navigationTitle("聊天记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { cancel() }
        }
        .onDisappear(perform: cancel)
    }

    private func header(_ record: ForwardedRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("合并转发", systemImage: "text.bubble.fill").font(.caption.weight(.semibold)).foregroundStyle(.teal)
            Text(verbatim: record.title ?? String(localized: "聊天记录")).font(.title2.bold())
            if let summary = record.summary {
                Text(verbatim: summary).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func transcript(_ record: ForwardedText) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(verbatim: record.transcript)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if record.truncated {
                Label("记录过长，已省略部分内容", systemImage: "ellipsis.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
    }

    private func load() {
        guard let workspace, allowed, !loading, scene == .active else { return }
        failed = false
        loading = true
        task = Task {
            defer {
                if !Task.isCancelled { loading = false; task = nil }
            }
            do {
                let result = try await workspace.loadForwarded(key)
                guard !Task.isCancelled, allowed, scene == .active, store.forwarded(for: key) != nil else { return }
                transient = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func cancel() {
        task?.cancel()
        task = nil
        transient = nil
        loading = false
    }
}
