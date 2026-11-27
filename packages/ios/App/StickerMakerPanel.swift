import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct StickerMakerPanel: View {
    /// Nil when preparing an explicitly shared MCP asset, not a send draft.
    let recipient: String?
    let workspace: NativeWorkspace?
    let use: (OutgoingSticker) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var photo: PhotosPickerItem?
    @State private var movie: PhotosPickerItem?
    @State private var files = false
    @State private var source: Source?
    @State private var loading = false
    @State private var rendering = false
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var edge = 240
    @State private var fps = 6
    @State private var start = 0.0
    @State private var span = 0.0
    @State private var preview: OutgoingSticker?
    @State private var note: String?
    @State private var confirmSaved = false
    @State private var saving = false
    @State private var saved: StickerLibraryOutcome?

    private enum Source: Sendable {
        case image(PickedStickerImage), movie(PickedStickerMovie)

        var duration: Int {
            switch self {
            case .image(let image): image.durationMs
            case .movie(let movie): movie.durationMs
            }
        }

        var isMovie: Bool { if case .movie = self { true } else { false } }
        var label: String { isMovie ? String(localized: "视频片段") : (duration > 0 ? String(localized: "动态 GIF") : String(localized: "静态图片")) }
    }

    private var maximumSpan: Double {
        let cap = source?.isMovie == true ? min(10_000, 60_000 / fps) : 10_000
        return min(Double(source?.duration ?? 0), Double(cap))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("在 iPhone 上把图片或视频片段做成表情。生成和预览不会上传素材。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                            choice(String(localized: "图片"), "photo")
                        }
                        PhotosPicker(selection: $movie, matching: .videos, preferredItemEncoding: .current) {
                            choice(String(localized: "视频"), "film")
                        }
                        Button { files = true } label: { choice(String(localized: "文件"), "folder") }
                    }
                    .buttonStyle(.bordered)
                    .disabled(saving)
                    if loading { ProgressView("正在读取素材…") }
                    if let source {
                        settings(source)
                        Button(action: render) {
                            Label(rendering ? String(localized: "正在生成…") : String(localized: "生成预览"), systemImage: "sparkles")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(rendering || saving || loading)
                    }
                    if let preview { result(preview) }
                    if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
                .padding(20)
            }
            .navigationTitle("自制表情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            load { try await item.loadTransferable(type: PickedStickerImage.self).map(Source.image) }
            photo = nil
        }
        .onChange(of: movie) { _, item in
            guard let item else { return }
            load { try await item.loadTransferable(type: PickedStickerMovie.self).map(Source.movie) }
            movie = nil
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.image, .movie]) { result in
            switch result {
            case .success(let url):
                load {
                    if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                        return .movie(try await PickedStickerMovie.read(url))
                    }
                    return .image(try PickedStickerImage.read(url))
                }
            case .failure: note = String(localized: "无法读取选中的素材。")
            }
        }
        .confirmationDialog("收藏这个表情？", isPresented: $confirmSaved, titleVisibility: .visible) {
            Button("上传并收藏") { save() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("仅上传生成后的 GIF 到当前微信账号，不会发给联系人，也不会上传原始素材。")
        }
        .onChange(of: scene) { _, phase in if phase == .background { clear() } }
        .onDisappear(perform: clear)
    }

    nonisolated private func choice(_ title: String, _ icon: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon).font(.headline)
            Text(title).font(.subheadline)
        }
        .frame(maxWidth: .infinity, minHeight: 54)
    }

    private func settings(_ source: Source) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(source.label, systemImage: source.isMovie ? "film" : "photo")
                .font(.headline)
            Picker("最大边长", selection: $edge) {
                ForEach(source.isMovie ? [160, 240, 320] : [160, 240, 320, 512], id: \.self) {
                    Text("\($0) px").tag($0)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("最大边长")
            if source.isMovie {
                Picker("帧率", selection: $fps) {
                    ForEach([4, 6, 10, 12], id: \.self) { Text(String(localized: "stickers.fps", defaultValue: "\($0) 帧/秒")).tag($0) }
                }
            }
            if source.duration > 0 {
                let latest = max(0, Double(source.duration) - span)
                let available = min(maximumSpan, Double(source.duration) - start)
                let minimum = min(200, available)
                Text(String(localized: "stickers.clip", defaultValue: "起点 \(seconds(start)) · 时长 \(seconds(span))"))
                    .font(.subheadline.monospacedDigit())
                if latest > 0 {
                    Text("起点").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    Slider(value: $start, in: 0...latest, step: 1).accessibilityLabel("片段起点")
                        .accessibilityValue(seconds(start))
                }
                if available > minimum {
                    Text("时长").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    Slider(value: $span, in: minimum...available, step: 1).accessibilityLabel("片段时长")
                        .accessibilityValue(seconds(span))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        .disabled(rendering || saving)
        .onChange(of: edge) { resetPreview() }
        .onChange(of: fps) {
            span = min(span, maximumSpan)
            resetPreview()
        }
        .onChange(of: start) { resetPreview() }
        .onChange(of: span) { resetPreview() }
    }

    private func result(_ item: OutgoingSticker) -> some View {
        VStack(spacing: 10) {
            AnimatedSticker(frames: item.frames)
                .frame(width: 150, height: 150)
                .padding(12)
                .background(.teal.opacity(0.1), in: RoundedRectangle(cornerRadius: 20))
                .accessibilityLabel("生成的表情预览")
            Text(String(localized: "stickers.pack.frames", defaultValue: "\(item.frames.images.count) 帧 · \((item.original.count + 1023) / 1024) KiB"))
                .font(.caption).foregroundStyle(.secondary)
            if let recipient {
                Button { use(item) } label: {
                    Label("用于当前会话", systemImage: "bubble.left").frame(minHeight: 44)
                }
                Text(String(localized: "stickers.chat.review", defaultValue: "接下来可在「\(recipient)」的表情面板确认发送。"))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Button { use(item) } label: {
                    Label("向本次 MCP 接入共享 GIF", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Text("只共享生成后的 GIF 和预览，不共享原始素材，不收藏，也不发送。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if workspace?.phase == .connected {
                Button { confirmSaved = true } label: {
                    Label(saved == .accepted ? String(localized: "已收藏") : String(localized: "收藏到微信"), systemImage: "heart")
                        .frame(minHeight: 44)
                }
                .disabled(saved == .accepted || saved == .needsReview || saving)
            }
            if saving { ProgressView("正在同步收藏…") }
            if let saved, saved != .accepted {
                Text(saved.title).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func seconds(_ milliseconds: Double) -> String {
        let amount = (milliseconds / 1000).formatted(.number.precision(.fractionLength(2)))
        return String(localized: "stickers.seconds", defaultValue: "\(amount) 秒")
    }

    private func resetPreview() {
        preview = nil
        saved = nil
        note = nil
    }

    private func clear() {
        generation = UUID()
        task?.cancel()
        task = nil
        source = nil
        loading = false
        rendering = false
        resetPreview()
    }

    private func load(_ reader: @Sendable @escaping () async throws -> Source?) {
        guard !saving else { return }
        clear()
        let request = generation
        loading = true
        task = Task {
            let worker = Task.detached(priority: .userInitiated, operation: reader)
            do {
                let selected = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard request == generation, !Task.isCancelled else { return }
                guard let selected else { throw StickerIssue.unsupported }
                edge = 240
                fps = 6
                start = 0
                source = selected
                span = min(maximumSpan, selected.isMovie ? 5_000 : 10_000)
            } catch {
                if request == generation, !Task.isCancelled {
                    note = String(localized: "无法读取素材。试试 16 MiB 以内的图片，或 96 MiB、15 分钟以内的视频。")
                }
            }
            if request == generation { loading = false; task = nil }
        }
    }

    private func render() {
        guard let source, !rendering, !saving, !loading else { return }
        resetPreview()
        rendering = true
        generation = UUID()
        let request = generation
        let edge = edge
        let fps = fps
        let segment = StickerSegment(startMs: Int(start.rounded()), durationMs: Int(span.rounded()))
        task = Task {
            let worker = Task.detached(priority: .userInitiated) {
                switch source {
                case .movie(let movie):
                    return try await StickerMaker.render(movie.gif(in: segment, edge: edge, fps: fps), edge: edge)
                case .image(let image):
                    let full = segment.startMs == 0 && segment.durationMs == image.durationMs
                    let trim = full || image.durationMs == 0 ? nil : segment
                    if let trim, !trim.fits(image.durationMs) { throw StickerIssue.unsupported }
                    return try StickerMaker.render(image.data, edge: edge, trim: trim)
                }
            }
            do {
                let rendered = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if request == generation, !Task.isCancelled { preview = rendered }
            } catch {
                if request == generation, !Task.isCancelled {
                    note = String(localized: "无法生成合规 GIF。试试缩短片段、降低帧率或选更小的边长（最多 60 帧、512 KiB）。")
                }
            }
            if request == generation { rendering = false; task = nil }
        }
    }

    private func save() {
        guard let preview, let workspace, workspace.phase == .connected,
              !saving, saved != .accepted, saved != .needsReview else { return }
        let request = generation
        saving = true
        Task {
            let outcome = await workspace.savePreparedSticker(preview)
            if request == generation { saved = outcome }
            saving = false
        }
    }
}
