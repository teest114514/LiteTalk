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

@Observable
@MainActor
final class TimelineRowVisibility {
    var isVisible = false
    var isHalfVisible = false
}

private struct TimelineRowVisibilityKey: EnvironmentKey {
    static let defaultValue: TimelineRowVisibility? = nil
}

extension EnvironmentValues {
    var timelineRowVisibility: TimelineRowVisibility? {
        get { self[TimelineRowVisibilityKey.self] }
        set { self[TimelineRowVisibilityKey.self] = newValue }
    }
}

private struct MediaRowVisibilityModifier: ViewModifier {
    @Environment(\.timelineRowVisibility) private var rowVisibility
    let changed: (Bool) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if let rowVisibility {
            content
                .onChange(of: rowVisibility.isVisible, initial: true) { _, visible in
                    changed(visible)
                }
                .onDisappear { changed(false) }
        } else if #available(iOS 18, macOS 15, *) {
            content
                .onScrollVisibilityChange(threshold: 0.1, changed)
                .onAppear { changed(true) }
                .onDisappear { changed(false) }
        } else {
            content
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return false }
                    return AutomaticMediaItem.visibleEnough(proxy.frame(in: .scrollView(axis: .vertical)), in: viewport.size)
                } action: { changed($0) }
        }
    }
}

extension View {
    func mediaRowVisibility(_ changed: @escaping (Bool) -> Void) -> some View {
        modifier(MediaRowVisibilityModifier(changed: changed))
    }
}

@MainActor
private final class InlineStickerFramesCache {
    static let shared = InlineStickerFramesCache()
    private final class Box: NSObject {
        let frames: StickerFrames
        init(_ frames: StickerFrames) { self.frames = frames }
    }
    private let cache: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 24
        return c
    }()
    func get(_ key: MessageKey, digest: String?) -> StickerFrames? {
        cache.object(forKey: "\(key.threadID)|\(key.serverOrLocalID)|\(digest ?? "")" as NSString)?.frames
    }
    func put(_ frames: StickerFrames, key: MessageKey, digest: String?) {
        cache.setObject(Box(frames), forKey: "\(key.threadID)|\(key.serverOrLocalID)|\(digest ?? "")" as NSString)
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
    var scrollState: TimelineScrollState? = nil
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
        let cachedFrames = onScreen ? InlineStickerFramesCache.shared.get(key, digest: sticker.digest) : nil
        let original = (onScreen && cachedFrames == nil) ? workspace?.cachedStickerAnimation(key, in: store, cachedOnly: true) : nil
        let demand: Demand? = (onScreen && cachedFrames == nil && (original != nil || sticker.protectedPacket != nil))
            ? .init(source: sticker, data: original, cacheRevision: workspace?.verifiedStickerCacheRevision, queueRevision: workspace?.downloadQueueRevision) : nil
        let still = (onScreen && cachedFrames == nil) ? workspace?.cachedStickerThumbnail(key, in: store, cachedOnly: true) : nil
        Group {
            if let frames = cachedFrames ?? (decoded?.demand == demand && onScreen ? decoded?.frames : nil) {
                AnimatedSticker(frames: frames, animated: onScreen && scrollState?.isScrolling != true)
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
                InlineStickerFramesCache.shared.put(frames, key: key, digest: demand.source.digest)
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

    private enum TrayTab: Hashable {
        case saved
        case pack(String)
        case builtin
    }

    private struct Entry: Identifiable, Sendable {
        let title: String
        let sticker: OutgoingSticker
        var id: String { sticker.id }
    }

    private struct PreviewSelection: Identifiable {
        let id: String
        let pack: String?
    }

    @State private var tab: TrayTab = .builtin
    @State private var initializedTab = false
    @State private var catalog: [Entry] = []
    @State private var savedIDs: [String] = []
    @State private var savedLoaded = false
    @State private var savedLimit = 28
    @State private var addedPacks: [StickerPackRow] = []
    @State private var packEntries: [String: [StickerPackEntry]] = [:]
    @State private var cachedBundles: [String: StickerPackBundle] = [:]
    @State private var loadingTray = false
    @State private var sendingID: String?
    @State private var editMode = false
    @State private var mutating = false
    @State private var pendingRemoval: String?
    @State private var previewTarget: PreviewSelection?
    @State private var showImport = false
    @State private var showMaker = false
    @State private var showLibrary = false
    @State private var reading = false
    @State private var message: String?
    @State private var pending: Task<Void, Never>?

    private var isConnected: Bool { workspace?.phase == .connected }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isConnected {
                    collectionTabs
                    Divider()
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let message {
                            Text(verbatim: message)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 14)
                                .padding(.top, 8)
                        }
                        if simulated {
                            Text("仅在本机演示，不会上传表情。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                        }
                        trayBody
                    }
                    .padding(.vertical, 12)
                }
                Divider()
                bottomBar
            }
            .navigationTitle("表情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if tab == .saved, isConnected, !savedIDs.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(editMode ? "完成" : "编辑") {
                            editMode.toggle()
                        }
                        .disabled(mutating || sendingID != nil)
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onAppear {
            if !initializedTab {
                initializedTab = true
                tab = isConnected ? .saved : .builtin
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
        .task(id: isConnected) {
            if isConnected {
                await refreshLibrary()
            } else {
                savedIDs = []
                addedPacks = []
                savedLoaded = false
                tab = .builtin
            }
        }
        .task(id: tab) {
            editMode = false
            if case .pack(let packID) = tab {
                await loadPackIfNeeded(packID)
            }
        }
        .onChange(of: workspace?.stickerLibraryUpdate) { _, _ in
            guard isConnected else { return }
            Task { await refreshLibrary() }
        }
        .sheet(isPresented: $showMaker) {
            StickerMakerPanel(recipient: recipient, workspace: workspace) { draft in
                showMaker = false
                submit(draft)
                dismiss()
            }
        }
        .sheet(isPresented: $showLibrary) {
            if let workspace {
                NavigationStack {
                    StickerLibraryPanel(workspace: workspace, initialTab: .catalog) { draft in
                        showLibrary = false
                        submit(draft)
                        dismiss()
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showLibrary = false }
                        }
                    }
                }
            }
        }
        .sheet(item: $previewTarget) { target in
            if let workspace {
                NavigationStack {
                    StickerLibraryAssetPanel(
                        workspace: workspace,
                        id: target.id,
                        pack: target.pack,
                        select: { draft in
                            previewTarget = nil
                            submit(draft)
                            dismiss()
                        },
                        canSelect: true,
                        restoreAdded: target.pack != nil
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { previewTarget = nil }
                        }
                    }
                }
            }
        }
        .alert("从微信收藏中移除此表情？", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        )) {
            Button("移除", role: .destructive) {
                if let id = pendingRemoval { mutateSaved(.remove(id)) }
                pendingRemoval = nil
            }
            Button(AppLanguage.text("取消"), role: .cancel) { pendingRemoval = nil }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.gif, .png, .jpeg]) { result in
            switch result {
            case .success(let url): importStickerFile(url)
            case .failure: message = AppLanguage.text("无法读取选中的图片或 GIF。")
            }
        }
        .onDisappear { pending?.cancel() }
    }

    private var collectionTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                tabChip(selected: tab == .saved, title: "收藏", systemImage: "heart.fill", pack: nil) {
                    tab = .saved
                }
                if let workspace {
                    ForEach(addedPacks) { pack in
                        tabChip(selected: tab == .pack(pack.id), title: pack.displayTitle, systemImage: nil, pack: (workspace, pack)) {
                            tab = .pack(pack.id)
                        }
                    }
                }
                tabChip(selected: tab == .builtin, title: "默认", systemImage: "face.smiling", pack: nil) {
                    tab = .builtin
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func tabChip(
        selected: Bool,
        title: String,
        systemImage: String?,
        pack: (NativeWorkspace, StickerPackRow)?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let (ws, row) = pack {
                    StickerPackIconView(workspace: ws, packID: row.id, hasIcon: row.hasIcon == true, size: 22)
                } else if let systemImage {
                    Image(systemName: systemImage).font(.caption.weight(.semibold))
                }
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(selected ? Color.teal.opacity(0.18) : Color.secondary.opacity(0.10), in: Capsule())
            .foregroundStyle(selected ? Color.teal : Color.primary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var trayBody: some View {
        switch tab {
        case .saved:
            if let workspace {
                savedGrid(workspace: workspace)
            } else {
                builtinGrid
            }
        case .pack(let packID):
            if let workspace {
                packGrid(workspace: workspace, packID: packID)
            } else {
                builtinGrid
            }
        case .builtin:
            builtinGrid
        }
    }

    @ViewBuilder
    private func savedGrid(workspace: NativeWorkspace) -> some View {
        if !savedLoaded && loadingTray {
            ProgressView("正在同步收藏表情…")
                .frame(maxWidth: .infinity, minHeight: 120)
        } else if savedIDs.isEmpty {
            ContentUnavailableView(
                "还没有收藏表情",
                systemImage: "heart",
                description: Text("可以从聊天记录长按/点击表情收藏，或使用下方「自制表情」。")
            )
            .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            let visible = Array(savedIDs.prefix(savedLimit))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(Array(visible.enumerated()), id: \.element) { index, id in
                    VStack(spacing: 4) {
                        ZStack(alignment: .topTrailing) {
                            Button {
                                if editMode {
                                    previewTarget = PreviewSelection(id: id, pack: nil)
                                } else {
                                    Task { await sendLibrarySticker(id: id, pack: nil) }
                                }
                            } label: {
                                StickerGridTile(workspace: workspace, id: id, pack: nil, restoreAdded: false)
                                    .overlay {
                                        if sendingID == id {
                                            RoundedRectangle(cornerRadius: 10)
                                                .fill(.ultraThinMaterial)
                                            ProgressView()
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .disabled(sendingID != nil || mutating)
                            .contextMenu {
                                Button {
                                    previewTarget = PreviewSelection(id: id, pack: nil)
                                } label: {
                                    Label("预览大图", systemImage: "magnifyingglass")
                                }
                                if index > 0 {
                                    Button { mutateSaved(.move(id, after: nil)) } label: {
                                        Label("移至首位", systemImage: "arrow.up.to.line")
                                    }
                                }
                                if index > 1 {
                                    Button { mutateSaved(.move(id, after: savedIDs[index - 2])) } label: {
                                        Label("上移一位", systemImage: "arrow.up")
                                    }
                                }
                                if index + 1 < savedIDs.count {
                                    Button { mutateSaved(.move(id, after: savedIDs[index + 1])) } label: {
                                        Label("下移一位", systemImage: "arrow.down")
                                    }
                                }
                                Button(role: .destructive) { pendingRemoval = id } label: {
                                    Label(AppLanguage.text("从收藏移除"), systemImage: "heart.slash")
                                }
                            }

                            if editMode {
                                Button {
                                    pendingRemoval = id
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.white, .red)
                                }
                                .offset(x: 4, y: -4)
                                .disabled(mutating)
                            }
                        }

                        if editMode {
                            HStack(spacing: 6) {
                                Button {
                                    mutateSaved(.move(id, after: index > 1 ? savedIDs[index - 2] : nil))
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity, minHeight: 24)
                                }
                                .disabled(mutating || index == 0)

                                Button {
                                    mutateSaved(.move(id, after: savedIDs[index + 1]))
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity, minHeight: 24)
                                }
                                .disabled(mutating || index + 1 >= savedIDs.count)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)

            if savedLimit < savedIDs.count {
                Button("加载更多（剩余 \(savedIDs.count - savedLimit) 个）") {
                    savedLimit += 28
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
    }

    @ViewBuilder
    private func packGrid(workspace: NativeWorkspace, packID: String) -> some View {
        if let bundle = cachedBundles[packID] {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(bundle.entries, id: \.id) { entry in
                    Button {
                        Task { await sendCachedBundleEntry(entry, bundle: bundle) }
                    } label: {
                        PackArchiveThumbnail(bytes: bundle.thumbnail(entry), edge: 68)
                            .frame(maxWidth: .infinity)
                            .aspectRatio(1, contentMode: .fit)
                            .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                if sendingID == entry.id {
                                    RoundedRectangle(cornerRadius: 10).fill(.ultraThinMaterial)
                                    ProgressView()
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(sendingID != nil)
                }
            }
            .padding(.horizontal, 14)
        } else if let entries = packEntries[packID] {
            if entries.isEmpty {
                ContentUnavailableView("此表情包暂无可用表情", systemImage: "face.smiling")
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(entries) { entry in
                        VStack(spacing: 3) {
                            Button {
                                Task { await sendLibrarySticker(id: entry.id, pack: packID) }
                            } label: {
                                StickerGridTile(workspace: workspace, id: entry.id, pack: packID, restoreAdded: true)
                                    .overlay {
                                        if sendingID == entry.id {
                                            RoundedRectangle(cornerRadius: 10).fill(.ultraThinMaterial)
                                            ProgressView()
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .disabled(sendingID != nil)
                            .contextMenu {
                                Button {
                                    previewTarget = PreviewSelection(id: entry.id, pack: packID)
                                } label: {
                                    Label("预览大图", systemImage: "magnifyingglass")
                                }
                            }
                            if let cap = entry.caption, !cap.isEmpty {
                                Text(cap).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
        } else {
            ProgressView("正在加载表情包…")
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    private var builtinGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 12) {
            ForEach(catalog) { entry in
                Button {
                    submit(entry.sticker)
                    dismiss()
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
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.title)
            }
        }
        .padding(.horizontal, 14)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button { showMaker = true } label: {
                Label("自制表情", systemImage: "sparkles")
                    .font(.caption.weight(.medium))
            }
            .disabled(reading || sendingID != nil)

            Button { showImport = true } label: {
                Label(reading ? AppLanguage.text("读取中…") : AppLanguage.text("导入图片/GIF"), systemImage: "doc.badge.plus")
                    .font(.caption.weight(.medium))
            }
            .disabled(reading || sendingID != nil)

            Spacer()

            if isConnected {
                Button { showLibrary = true } label: {
                    Label("表情商店", systemImage: "bag")
                        .font(.caption.weight(.medium))
                }
                .disabled(reading || sendingID != nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.thinMaterial)
    }

    private func refreshLibrary() async {
        guard let workspace, isConnected else { return }
        loadingTray = true
        defer { loadingTray = false }
        async let savedTask = try? workspace.stickerLibrary(["command": "saved"])
        async let packsTask = try? workspace.stickerLibrary(["command": "packs", "added": true])
        let (savedRes, packsRes) = await (savedTask, packsTask)
        guard !Task.isCancelled else { return }
        if let savedRes {
            savedIDs = savedRes.saved ?? []
            savedLoaded = true
        }
        if let packsRes {
            addedPacks = packsRes.packs ?? []
        }
    }

    private func loadPackIfNeeded(_ packID: String) async {
        guard let workspace, isConnected else { return }
        if cachedBundles[packID] != nil || packEntries[packID] != nil { return }
        if let local = await workspace.cachedStickerPack(packID), !Task.isCancelled {
            cachedBundles[packID] = local
            return
        }
        if let detail = try? await workspace.stickerLibrary(["command": "detail", "pack": packID]),
           !Task.isCancelled {
            packEntries[packID] = (detail.entries ?? []).filter(\.isLoadable)
        }
    }

    private func sendLibrarySticker(id: String, pack: String?) async {
        guard let workspace, sendingID == nil else { return }
        sendingID = id
        message = nil
        defer { sendingID = nil }
        do {
            let bytes = try await StickerTileLoader.shared.fetchBytes(
                workspace: workspace,
                id: id,
                pack: pack,
                restoreAdded: pack != nil
            )
            let draft = try await OutgoingSticker.prepare(bytes)
            guard !Task.isCancelled else { return }
            submit(draft)
            dismiss()
        } catch {
            if !Task.isCancelled {
                message = "该表情暂时无法发送，可长按预览或重新下载整包。"
            }
        }
    }

    private func sendCachedBundleEntry(_ entry: StickerPackBundle.Entry, bundle: StickerPackBundle) async {
        guard sendingID == nil else { return }
        sendingID = entry.id
        message = nil
        defer { sendingID = nil }
        do {
            let bytes = bundle.original(entry)
            let draft = try await OutgoingSticker.prepare(bytes)
            guard !Task.isCancelled else { return }
            submit(draft)
            dismiss()
        } catch {
            if !Task.isCancelled {
                message = "该表情格式暂不支持直接发送。"
            }
        }
    }

    private func mutateSaved(_ edit: StickerLibraryEdit) {
        guard let workspace, !mutating else { return }
        mutating = true
        message = nil
        Task {
            let outcome = await workspace.changeStickerLibrary(edit)
            if outcome != .accepted {
                message = outcome.title
            }
            await refreshLibrary()
            mutating = false
        }
    }

    private func importStickerFile(_ url: URL) {
        guard !reading else { return }
        reading = true
        message = nil
        pending = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try OutgoingFile.read(url, limit: OutgoingSticker.maxBytes).bytes
            }
            defer { reading = false; pending = nil }
            do {
                let bytes = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                let draft = try await OutgoingSticker.prepare(bytes)
                guard !Task.isCancelled else { return }
                submit(draft)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    message = AppLanguage.text("请选择 1 MiB 以内、每边不超过 512 像素的 GIF、PNG 或 JPEG。")
                }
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
                    showingOriginal = true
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
