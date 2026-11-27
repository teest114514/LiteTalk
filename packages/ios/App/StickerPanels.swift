import SwiftUI
import UniformTypeIdentifiers

struct StickerSelection: Identifiable {
    let key: MessageKey
    var id: MessageKey { key }
}

struct StickerCard: View {
    let note: String?

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "face.smiling")
                .font(.title3.weight(.semibold)).foregroundStyle(.teal)
                .frame(width: 44, height: 44)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("表情").font(.subheadline.weight(.semibold))
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

struct AnimatedSticker: View {
    let frames: StickerFrames
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        if reduceMotion || !animated || frames.images.count < 2 {
            content(0)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                let elapsed = max(0, context.date.timeIntervalSince(start))
                let position = elapsed.truncatingRemainder(dividingBy: max(0.04, frames.duration))
                content(frames.ends.firstIndex(where: { $0 > position }) ?? 0)
            }
        }
    }

    private func content(_ index: Int) -> some View {
        Image(decorative: frames.images[index], scale: 1)
            .resizable().scaledToFit()
    }
}

@MainActor
struct StickerComposePanel: View {
    let recipient: String
    let simulated: Bool
    var workspace: NativeWorkspace? = nil
    let submit: (OutgoingSticker) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: [Entry] = []
    @State private var selected: OutgoingSticker?
    @State private var showImport = false
    @State private var showMaker = false
    @State private var reading = false
    @State private var message: String?
    @State private var pending: Task<Void, Never>?

    private struct Entry: Identifiable, Sendable {
        let title: String
        let sticker: OutgoingSticker
        var id: String { sticker.id }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label(recipient, systemImage: "bubble.left")
                        .font(.headline)
                    if let selected {
                        AnimatedSticker(frames: selected.frames)
                            .frame(width: 144, height: 144)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel("所选表情预览")
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 12) {
                        ForEach(catalog) { entry in
                            Button {
                                selected = entry.sticker
                                message = nil
                            } label: {
                                VStack(spacing: 6) {
                                    AnimatedSticker(frames: entry.sticker.frames, animated: false)
                                        .frame(height: 64)
                                        .clipShape(RoundedRectangle(cornerRadius: 9))
                                    Text(entry.title).font(.caption)
                                }
                                .frame(maxWidth: .infinity, minHeight: 88)
                                .padding(6)
                                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                .overlay {
                                    if selected?.id == entry.id {
                                        RoundedRectangle(cornerRadius: 12).strokeBorder(.teal, lineWidth: 2)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(entry.title)
                            .accessibilityAddTraits(selected?.id == entry.id ? .isSelected : [])
                        }
                    }
                    if let workspace {
                        NavigationLink {
                            StickerLibraryPanel(workspace: workspace) { sticker in
                                selected = sticker
                                message = nil
                            }
                        } label: {
                            Label("收藏与表情包", systemImage: "heart.square")
                                .frame(minHeight: 44)
                        }
                    }
                    Button { showMaker = true } label: {
                        Label("自制表情", systemImage: "sparkles")
                            .frame(minHeight: 44)
                    }
                    .disabled(reading)
                    Button { showImport = true } label: {
                        Label(reading ? String(localized: "正在读取…") : String(localized: "从「文件」选取 GIF"), systemImage: "doc.badge.plus")
                            .frame(minHeight: 44)
                    }
                    .disabled(reading)
                    if simulated {
                        Text("仅在本机演示，不会上传表情。").font(.footnote).foregroundStyle(.secondary)
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(20)
            }
            .navigationTitle("选择表情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                Button {
                    guard let selected, !reading else { return }
                    self.selected = nil
                    submit(selected)
                } label: {
                    Label(simulated ? String(localized: "本机演示") : String(localized: "发送表情"), systemImage: "arrow.up.circle.fill")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected == nil || reading)
                .padding()
                .background(.thinMaterial)
            }
        }
        .task {
            let shelf = Task.detached(priority: .userInitiated) {
                [String(localized: "心意"), String(localized: "好呀"), String(localized: "闪亮")].enumerated().compactMap { index, title in
                    (try? OutgoingSticker.builtin(UInt8(index))).map { Entry(title: title, sticker: $0) }
                }
            }
            let entries = await shelf.value
            if !Task.isCancelled { catalog = entries }
        }
        .sheet(isPresented: $showMaker) {
            StickerMakerPanel(recipient: recipient, workspace: workspace) { draft in
                selected = draft
                message = nil
                showMaker = false
            }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.gif]) { result in
            switch result {
            case .success(let url): importGIF(url)
            case .failure: message = String(localized: "无法读取选中的 GIF。")
            }
        }
        .onDisappear { pending?.cancel() }
    }

    private func importGIF(_ url: URL) {
        guard !reading else { return }
        reading = true
        message = nil
        pending = Task {
            let worker = Task.detached(priority: .userInitiated) { try OutgoingSticker.read(url) }
            defer { reading = false; pending = nil }
            do {
                let draft = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                selected = draft
            } catch {
                if !Task.isCancelled { message = String(localized: "请选择 512 KiB 以内、每边不超过 512 像素且不超过 60 帧的 GIF。") }
            }
        }
    }
}

@MainActor
struct StickerPreviewPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var allowsLibraryChanges = true
    var quoted = false
    var permits: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @State private var frames: StickerFrames?
    @State private var retry = 0
    @State private var saving = false
    @State private var saveOutcome: StickerLibraryOutcome?
    @State private var failed = false

    private var available: AttachedSticker? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let sticker = quoted ? store.quotedMedia(for: key)?.sticker : store.sticker(for: key),
              sticker.protectedPacket != nil else { return nil }
        return sticker
    }

    var body: some View {
        NavigationStack {
            Group {
                if available == nil {
                    ContentUnavailableView("表情已不可查看", systemImage: "lock")
                } else if let frames {
                    VStack(spacing: 16) {
                        AnimatedSticker(frames: frames)
                            .frame(maxWidth: 240, maxHeight: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .accessibilityLabel("表情预览")
                        if allowsLibraryChanges, !quoted, let workspace, let digest = available?.digest {
                            Button {
                                guard allowsLibraryChanges, permits(), !saving, saveOutcome != .accepted else { return }
                                saving = true
                                Task {
                                    guard permits() else { saving = false; return }
                                    saveOutcome = await workspace.changeStickerLibrary(.save(digest), original: key)
                                    saving = false
                                }
                            } label: {
                                Label(saveOutcome == .accepted ? String(localized: "已收藏") : String(localized: "收藏到微信"), systemImage: "heart")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .disabled(saving || saveOutcome == .accepted || saveOutcome == .needsReview)
                            if saving { ProgressView("正在同步收藏…") }
                            if let saveOutcome, saveOutcome != .accepted {
                                Text(saveOutcome.title).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding()
                } else if failed {
                    VStack(spacing: 12) {
                        Label("暂时无法查看表情", systemImage: "face.smiling")
                        Button("重新加载") { retry += 1 }.buttonStyle(.borderedProminent)
                    }
                } else { ProgressView("正在校验表情…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(quoted ? String(localized: "引用表情") : String(localized: "表情"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .task(id: retry) {
            guard let source = available else { return }
            failed = false
            do {
                let data: Data
                if let workspace { data = try await workspace.downloadSticker(key, quoted: quoted, permits: permits) }
                else { data = try store.demoSticker(for: key) }
                guard !Task.isCancelled, available == source else { return }
                let decoded = try await Task.detached { try StickerFrames.decode(data, onlyGIF: false) }.value
                if !Task.isCancelled, available == source { frames = decoded }
            } catch {
                if !Task.isCancelled, available == source { failed = true }
            }
        }
        .onChange(of: available) { _, _ in frames = nil }
    }
}
