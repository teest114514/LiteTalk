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
                content(frames.frameIndex(at: max(0, context.date.timeIntervalSince(start))))
            }
        }
    }

    private func content(_ index: Int) -> some View {
        Image(decorative: frames.images[index], scale: 1)
            .resizable().scaledToFit()
    }
}

/// A cached outgoing sticker may retain its frames after its lazy row
/// scrolls off screen. Render a still without scheduling animation ticks.
struct VisibleAnimatedSticker: View {
    let frames: StickerFrames
    @State private var visible = false

    var body: some View {
        AnimatedSticker(frames: frames, animated: visible)
            .mediaRowVisibility { visible = $0 }
            .onDisappear { visible = false }
    }
}

extension View {
    @ViewBuilder
    func mediaRowVisibility(_ changed: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 18, macOS 15, *) {
            onScrollVisibilityChange(threshold: 0.1, changed)
                .onAppear { changed(true) }
                .onDisappear { changed(false) }
        } else {
            onGeometryChange(for: Bool.self) { proxy in
                guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return false }
                return AutomaticMediaItem.visibleEnough(proxy.frame(in: .scrollView(axis: .vertical)), in: viewport.size)
            } action: { changed($0) }
        }
    }
}

/// The existing visible-media queue owns network work. This view decodes
/// only a scoped cached original, keeps a still fallback, and releases its
/// small frame set as soon as the row leaves the screen.
@MainActor
struct InlineStickerBubble: View {
    let key: MessageKey
    let sticker: AttachedSticker
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Environment(\.scenePhase) private var scene
    @State private var visible = true
    @State private var decoded: Decoded?

    private struct Demand: Equatable {
        let source: AttachedSticker
        let data: Data?
        let cacheRevision: UUID?
        let queueRevision: UUID?
    }

    private struct Decoded {
        let demand: Demand
        let frames: StickerFrames
    }

    var body: some View {
        let onScreen = visible && scene == .active && store.sticker(for: key, cachedOnly: true) == sticker
        let original = onScreen ? workspace?.cachedStickerAnimation(key, in: store, cachedOnly: true) : nil
        let demand: Demand? = onScreen && (original != nil || sticker.protectedPacket != nil)
            ? .init(source: sticker, data: original, cacheRevision: workspace?.verifiedStickerCacheRevision, queueRevision: workspace?.downloadQueueRevision) : nil
        let still = onScreen ? workspace?.cachedStickerThumbnail(key, in: store, cachedOnly: true) : nil
        Group {
            if let decoded, decoded.demand == demand, onScreen {
                AnimatedSticker(frames: decoded.frames)
            } else if let still {
                Image(decorative: still, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "face.smiling").font(.title2).foregroundStyle(.teal)
            }
        }
        .frame(width: 100, height: 100)
        .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityLabel(AppLanguage.text("表情"))
        .mediaRowVisibility { showing in
            visible = showing
            if !showing { decoded = nil }
        }
        .task(id: demand) {
            guard !Task.isCancelled else { return }
            decoded = nil
            guard let demand else { return }
            do {
                let bytes: Data
                if let cached = demand.data { bytes = cached }
                else if let workspace {
                    guard let cached = await workspace.restoreVerifiedStickerAnimation(key, in: store) else { return }
                    bytes = cached
                } else { bytes = try store.demoSticker(for: key) }
                let frames = try await StickerFrames.presentation(bytes, maxDisplayEdge: 144)
                guard !Task.isCancelled, visible, scene == .active, store.sticker(for: key) == demand.source else { return }
                decoded = .init(demand: demand, frames: frames)
            } catch { /* Keep the thumbnail or the manual-open placeholder. */ }
        }
        .onDisappear { visible = false; decoded = nil }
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
                        Label(reading ? AppLanguage.text("正在读取…") : AppLanguage.text("从「文件」选取 GIF"), systemImage: "doc.badge.plus")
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
                    Label(simulated ? AppLanguage.text("本机演示") : AppLanguage.text("发送表情"), systemImage: "arrow.up.circle.fill")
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
                [AppLanguage.text("心意"), AppLanguage.text("好呀"), AppLanguage.text("闪亮")].enumerated().compactMap { index, title in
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
            case .failure: message = AppLanguage.text("无法读取选中的 GIF。")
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
                if !Task.isCancelled { message = AppLanguage.text("请选择 512 KiB 以内、每边不超过 512 像素且不超过 60 帧的 GIF。") }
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
    @Environment(\.scenePhase) private var scene
    @State private var frames: StickerFrames?
    @State private var showingOriginal = false
    @State private var retry = 0
    @State private var saving = false
    @State private var saveOutcome: StickerLibraryOutcome?
    @State private var problem: StickerDownloadIssue?
    @State private var failureLog: DownloadDiagnostic?

    private var available: AttachedSticker? {
        guard scene == .active, permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let sticker = quoted ? store.quotedMedia(for: key)?.sticker : store.sticker(for: key),
              sticker.hasRenderableSource else { return nil }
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
                        if showingOriginal, allowsLibraryChanges, !quoted, let workspace, let digest = available?.digest {
                            Button {
                                guard allowsLibraryChanges, permits(), !saving, saveOutcome != .accepted else { return }
                                saving = true
                                Task {
                                    guard permits() else { saving = false; return }
                                    saveOutcome = await workspace.changeStickerLibrary(.save(digest), original: key)
                                    saving = false
                                }
                            } label: {
                                Label(saveOutcome == .accepted ? AppLanguage.text("已收藏") : AppLanguage.text("收藏到微信"), systemImage: "heart")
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
                } else if let problem {
                    VStack(spacing: 12) {
                        Label(problem.title, systemImage: "face.smiling")
                        if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                        if problem == .addressNotApproved {
                            Text("微信表情地址会自动识别。这个来源无法安全访问，请让对方重新发送。")
                                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        } else if problem == .expired {
                            Text("如果这台 iPhone 从未校验过该表情，请让对方重新发送。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if problem != .noSource && problem != .cancelled && problem != .expired {
                            Button("重新加载") { retry += 1 }.buttonStyle(.borderedProminent)
                        }
                    }
                } else { ProgressView("正在校验表情…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(quoted ? AppLanguage.text("引用表情") : AppLanguage.text("表情"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .task(id: Load(source: available, retry: retry)) {
            guard !Task.isCancelled else { return }
            frames = nil
            showingOriginal = false
            problem = nil
            failureLog = nil
            guard let source = available else { return }
            var issue: StickerDownloadIssue = .noSource
            var originalTrace: [DownloadDiagnostic.Attempt] = []
            var previewTrace: [DownloadDiagnostic.Attempt] = []
            var attemptedThumbnail = false
            var originalIssue: StickerDownloadIssue?
            @MainActor func current() -> Bool { !Task.isCancelled && available == source }
            @MainActor func fetchThumbnail(recoverLength: Bool) async {
                guard current(), let workspace else { return }
                attemptedThumbnail = true
                do {
                    _ = try await workspace.previewStickerThumbnail(key, quoted: quoted, recoverLength: recoverLength,
                                                                       permits: current, display: { copy in
                        guard current(), !showingOriginal, let still = copy.images.first else { return }
                        frames = .init(images: [still], ends: [0.12])
                    })
                } catch {
                    guard current(), frames == nil else { return }
                    issue = .strongest(issue, .classify(error))
                    previewTrace = Array((previewTrace + ((error as? StickerReadFailure)?.attempts ?? [])).suffix(32))
                }
            }

            // If a small preview is offered, publish its first frame
            // immediately, then try upgrading it to the verified original.
            // A cached animation does not need a network thumbnail first.
            let cachedAnimation = quoted ? nil : workspace?.cachedStickerAnimation(key, in: store)
            if source.thumbnailPacket != nil, cachedAnimation == nil {
                await fetchThumbnail(recoverLength: false)
            }
            guard current() else { return }
            if source.protectedPacket != nil {
                do {
                    let data: Data
                    if let workspace { data = try await workspace.downloadSticker(key, quoted: quoted, permits: current) }
                    else { data = try store.demoSticker(for: key) }
                    let decoded = try await StickerFrames.presentation(data)
                    guard current() else { return }
                    frames = decoded
                    showingOriginal = !StickerFrames.isWXGF(data)
                    return
                } catch {
                    if !current() { return }
                    let failure = StickerDownloadIssue.classify(error)
                    originalIssue = failure
                    issue = .strongest(issue, failure)
                    originalTrace = (error as? StickerReadFailure)?.attempts ?? []
                }
            }
            // Preserve a usable first frame if the animation cannot load.
            // Recovery may find a verified still in older original packets.
            if frames == nil && (!attemptedThumbnail || originalIssue == .integrity) {
                await fetchThumbnail(recoverLength: originalIssue == .integrity)
            }
            if current(), frames == nil {
                problem = issue
                let trace = previewTrace.isEmpty ? originalTrace :
                    Array(originalTrace.suffix(16)) + Array(previewTrace.suffix(16))
                let kind: DownloadDiagnostic.Kind = source.protectedPacket == nil ? .stickerPreview : .sticker
                failureLog = .init(kind, issue == .format ? .decode : .request, .init(sticker: issue), attempts: trace)
            }
        }
        .onDisappear { frames = nil; showingOriginal = false }

    }

    private struct Load: Equatable {
        let source: AttachedSticker?
        let retry: Int
    }
}
