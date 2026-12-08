import SwiftUI
import ImageIO

@MainActor
struct StickerLibraryPanel: View {
    enum Tab: String, CaseIterable, Identifiable {
        case saved = "收藏", added = "已添加", catalog = "发现"
        var id: Self { self }
    }

    let workspace: NativeWorkspace
    var initialTab: Tab = .saved
    let select: (OutgoingSticker) -> Void
    @State private var tab: Tab = .saved
    @State private var initializedTab = false
    @State private var data: StickerLibraryResult?
    @State private var message: String?
    @State private var status: StickerLibraryOutcome?
    @State private var pendingRemoval: String?
    @State private var mutating = false
    @State private var loadingMore = false

    var body: some View {
        List {
            Picker("表情库", selection: $tab) {
                ForEach(Tab.allCases) { item in Text(LocalizedStringKey(item.rawValue)).tag(item) }
            }
            .pickerStyle(.segmented)
            .disabled(mutating)
            if let status { Text(status.title).font(.caption).foregroundStyle(.secondary) }
            if let message {
                Section { Text(message).foregroundStyle(.secondary) }
            } else if let data {
                if tab == .saved { saved(data.saved ?? []) }
                else { packs(data.packs ?? [], complete: data.complete == true) }
            } else {
                ProgressView("正在同步…")
            }
        }
        .navigationTitle("微信表情库")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !initializedTab {
                initializedTab = true
                if tab != initialTab { tab = initialTab }
            }
        }
        .task(id: tab) { data = nil; status = nil; await load() }
        .onChange(of: workspace.phase) { _, phase in
            if phase != .connected { data = nil; message = AppLanguage.text("账户已断开。") }
        }
        .onChange(of: workspace.stickerLibraryUpdate) { _, _ in
            guard tab != .catalog, !mutating, !loadingMore, workspace.phase == .connected,
                  let current = workspace.refreshedStickerLibrary else { return }
            data = current
            message = nil
        }
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新表情库").disabled(mutating)
            }
        }
        .alert("从微信收藏中移除此表情？", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        )) {
            Button("移除", role: .destructive) {
                if let id = pendingRemoval { mutate(.remove(id)) }
                pendingRemoval = nil
            }
            Button(AppLanguage.text("取消"), role: .cancel) { pendingRemoval = nil }
        }
    }

    @ViewBuilder private func saved(_ ids: [String]) -> some View {
        if ids.isEmpty {
            ContentUnavailableView("还没有收藏表情", systemImage: "heart",
                                   description: Text("可以从会话里的表情预览中收藏。"))
        } else {
            Section("收藏表情（\(ids.count)）") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                        NavigationLink {
                            StickerLibraryAssetPanel(workspace: workspace, id: id, pack: nil, select: select)
                        } label: {
                            StickerGridTile(workspace: workspace, id: id, pack: nil, restoreAdded: false)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if index > 0 {
                                Button { mutate(.move(id, after: nil)) } label: { Label("移至首位", systemImage: "arrow.up.to.line") }
                            }
                            if index > 1 {
                                Button { mutate(.move(id, after: ids[index - 2])) } label: { Label("上移一位", systemImage: "arrow.up") }
                            }
                            if index + 1 < ids.count {
                                Button { mutate(.move(id, after: ids[index + 1])) } label: { Label("下移一位", systemImage: "arrow.down") }
                            }
                            Button(role: .destructive) { pendingRemoval = id } label: { Label(AppLanguage.text("从收藏移除"), systemImage: "heart.slash") }
                        }
                        .disabled(mutating)
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder private func packs(_ rows: [StickerPackRow], complete: Bool) -> some View {
        if rows.isEmpty {
            ContentUnavailableView("暂时没有表情包", systemImage: "square.stack")
        } else {
            Section(tab == .added ? AppLanguage.text("已添加的表情包") : AppLanguage.text("目录精选")) {
                ForEach(rows) { row in
                    NavigationLink {
                        StickerPackPanel(workspace: workspace, pack: row, select: select)
                    } label: {
                        HStack(spacing: 12) {
                            StickerPackIconView(workspace: workspace, packID: row.id, hasIcon: row.hasIcon == true, size: 42)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.displayTitle).font(.headline)
                                if !row.caption.isEmpty { Text(row.caption).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    .disabled(mutating)
                }
            }
        }
        if !complete && tab == .catalog {
            Button(loadingMore ? AppLanguage.text("正在加载…") : AppLanguage.text("加载更多表情包")) {
                Task { await loadMore() }
            }
            .disabled(loadingMore || mutating)
        }
    }

    private func load() async {
        let current = tab
        let query: [String: Any] = current == .saved
            ? ["command":"saved"] : ["command":"packs", "added":current == .added]
        message = nil
        do {
            let result = try await workspace.stickerLibrary(query)
            guard !Task.isCancelled, current == tab else { return }
            data = result
        } catch StickerLibraryReadIssue.serviceRejected(let code) {
            guard !Task.isCancelled, current == tab else { return }
            data = nil
            message = "\(AppLanguage.text("服务端拒绝了此操作")) (\(code))"
        } catch {
            guard !Task.isCancelled, current == tab else { return }
            data = nil
            message = AppLanguage.text("未能读取微信表情库，可下拉重试。")
        }
    }

    private func loadMore() async {
        guard !loadingMore, tab == .catalog else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let page = try? await workspace.stickerLibrary(["command":"packs","added":false,"more":true]),
           !Task.isCancelled, tab == .catalog {
            data = page
        } else if !Task.isCancelled && tab == .catalog {
            message = AppLanguage.text("无法继续读取目录，请刷新后重试。")
        }
    }

    private func mutate(_ edit: StickerLibraryEdit) {
        guard !mutating else { return }
        mutating = true
        Task {
            status = await workspace.changeStickerLibrary(edit)
            await load()
            mutating = false
        }
    }
}

@MainActor
struct StickerPackPanel: View {
    let workspace: NativeWorkspace
    let pack: StickerPackRow
    let select: (OutgoingSticker) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var detail: StickerLibraryResult?
    @State private var failed = false
    @State private var mutating = false
    @State private var ask = false
    @State private var status: StickerLibraryOutcome?
    @State private var previewEntry: StickerPackEntry?
    @State private var previewFrames: StickerFrames?
    @State private var loadingPreview = false
    @State private var copiedPackID = false

    @State private var cached: StickerPackBundle?
    @State private var downloadStatus: StickerPackDownloadStatus?
    @State private var downloading = false
    @State private var askCacheRemoval = false
    @State private var cacheRemovalFailed = false

    private var busy: Bool { mutating || downloading }
    private var idsMatch: Bool {
        guard let cached, let live = detail?.entries else { return false }
        return cached.entries.map(\.id) == live.map(\.id)
    }
    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    if let previewFrames {
                        AnimatedSticker(frames: previewFrames)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else if loadingPreview {
                        ProgressView()
                            .frame(width: 72, height: 72)
                    } else {
                        StickerPackIconView(workspace: workspace, packID: pack.id, hasIcon: detail?.detail?.hasIcon ?? (pack.hasIcon == true), size: 64)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(pack.displayTitle).font(.title3.weight(.semibold))
                        if let previewEntry, let cap = previewEntry.caption, !cap.isEmpty {
                            Text(cap).font(.caption).foregroundStyle(.teal)
                        } else if !pack.caption.isEmpty {
                            Text(pack.caption).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            archiveSection
            if let status { Text(status.title).font(.caption).foregroundStyle(.secondary) }
            if let detail {
                if detail.detail?.eligible == true, let isAdded = detail.isAdded {
                    Section {
                        Button(role: isAdded ? .destructive : nil) { ask = true } label: {
                            Label(isAdded ? AppLanguage.text("从微信移除") : AppLanguage.text("免费添加到微信"), systemImage: isAdded ? "minus.circle" : "plus.circle")
                        }
                        .disabled(busy)
                    }
                    .alert(isAdded ? AppLanguage.text("移除此表情包？") : AppLanguage.text("添加这个免费表情包？"),
                                        isPresented: $ask) {
                        Button(isAdded ? AppLanguage.text("移除") : AppLanguage.text("免费添加"), role: isAdded ? .destructive : nil) {
                            change(added: !isAdded)
                        }
                        Button("取消", role: .cancel) {}
                    }
                } else {
                    Text("此表情包不可在这里添加或移除。").font(.caption).foregroundStyle(.secondary)
                }
                if cached == nil || !idsMatch {
                    let entries = detail.entries ?? []
                    Section(AppLanguage.text("stickers.pack.contents", defaultValue: "内容 · \(entries.count)")) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { _, entry in
                                if entry.isLoadable {
                                    VStack(spacing: 4) {
                                        if detail.isAdded == true {
                                            Button {
                                                Task { await selectEntry(entry) }
                                            } label: {
                                                StickerGridTile(
                                                    workspace: workspace,
                                                    id: entry.id,
                                                    pack: pack.id,
                                                    restoreAdded: true
                                                )
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(busy)
                                            .contextMenu {
                                                NavigationLink {
                                                    StickerLibraryAssetPanel(
                                                        workspace: workspace,
                                                        id: entry.id,
                                                        pack: pack.id,
                                                        select: select,
                                                        canSelect: true,
                                                        restoreAdded: true
                                                    )
                                                } label: {
                                                    Label("预览大图", systemImage: "magnifyingglass")
                                                }
                                            }
                                        } else {
                                            Button {
                                                Task { await previewPackEntry(entry) }
                                            } label: {
                                                StickerGridTile(
                                                    workspace: workspace,
                                                    id: entry.id,
                                                    pack: pack.id,
                                                    restoreAdded: false
                                                )
                                                .overlay {
                                                    if previewEntry?.id == entry.id {
                                                        RoundedRectangle(cornerRadius: 10).strokeBorder(.teal, lineWidth: 2)
                                                    }
                                                }
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(busy)
                                        }
                                        if let caption = entry.caption, !caption.isEmpty {
                                            Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                } else {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(.secondary.opacity(0.08))
                                        .aspectRatio(1, contentMode: .fit)
                                        .overlay {
                                            Image(systemName: "face.smiling")
                                                .foregroundStyle(.secondary)
                                        }
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
                Section("表情包 ID") {
                    HStack {
                        Text(pack.id)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(copiedPackID ? "已复制" : "复制") {
                            #if os(iOS)
                            UIPasteboard.general.string = pack.id
                            #endif
                            copiedPackID = true
                        }
                        .font(.caption)
                    }
                }
            } else if failed {
                Button("重新加载详情") { Task { await load() } }
            } else { ProgressView("正在读取详情…") }
        }
        .navigationTitle("表情包")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: workspace.phase) { _, phase in
            if phase != .connected { detail = nil; cached = nil; failed = true }
        }
        .refreshable { await load() }
        .alert("清除本机整包缓存？", isPresented: $askCacheRemoval) {
            Button("清除", role: .destructive) {
                Task {
                    guard !busy else { return }
                    mutating = true
                    let removed = await workspace.removeCachedStickerPack(pack.id)
                    if removed { cached = nil; downloadStatus = nil }
                    cacheRemovalFailed = !removed
                    mutating = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("不会把表情包从微信账户移除。")
        }
    }

    private func load() async {
        let local = await workspace.cachedStickerPack(pack.id)
        guard !Task.isCancelled else { return }
        cached = local
        if let value = try? await workspace.stickerLibrary(["command":"detail", "pack":pack.id]),
           !Task.isCancelled, value.detail?.id == pack.id {
            detail = value
            failed = false
        } else if !Task.isCancelled {
            detail = nil
            failed = true
        }
    }

    @ViewBuilder private var archiveSection: some View {
        if workspace.phase == .connected {
            Section {
                if let cached {
                    HStack(spacing: 10) {
                        PackArchiveThumbnail(bytes: cached.iconBytes(), edge: 42)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(AppLanguage.text("stickers.pack.cached", defaultValue: "已下载 · \(cached.entries.count) 个表情")).font(.headline)
                            Text("可从本机预览").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if detail != nil && !idsMatch {
                        Text("微信上的内容顺序已更新。本机旧版本仅可预览。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if detail?.isAdded != true {
                        Text("未确认已添加到微信，暂不可发送此包表情。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) { askCacheRemoval = true } label: {
                        Label("清除本机缓存", systemImage: "trash")
                    }
                    .disabled(busy)
                    if cacheRemovalFailed { Text("无法清除该缓存，请重试。").font(.caption) }
                } else if downloading {
                    ProgressView("正在下载并校验整包…")
                } else if detail?.isAdded == true || detail?.detail?.eligible == true {
                    Button { downloadPack() } label: {
                        Label(downloadStatus == .resumeAvailable ? AppLanguage.text("继续下载")
                              : AppLanguage.text(detail?.isAdded == true ? "重新下载整包" : "下载整包"),
                              systemImage: "arrow.down.circle")
                    }
                    .disabled(busy)
                    Text(detail?.isAdded == true
                         ? "只重新下载当前账号已添加的素材，不会再次领取或购买。"
                         : "下载会领取可用的免费素材，但不会自动添加到微信。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let downloadStatus, downloadStatus != .ready {
                    Text(downloadStatus.title).font(.caption).foregroundStyle(.secondary)
                    if let diagnostic = downloadStatus.downloadDiagnostic { DownloadLogButton(diagnostic: diagnostic) }
                }
            }
            if let cached {
                Section("本机表情") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                        ForEach(Array(cached.entries.enumerated()), id: \.element.id) { _, entry in
                            NavigationLink {
                                StickerLibraryAssetPanel(
                                    workspace: workspace, id: entry.id, pack: pack.id, select: select,
                                    cached: cached.original(entry), canSelect: idsMatch && detail?.isAdded == true,
                                    restoreAdded: detail?.isAdded == true
                                )
                            } label: {
                                PackArchiveThumbnail(bytes: cached.thumbnail(entry), edge: 68)
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(1, contentMode: .fit)
                                    .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .disabled(busy)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func downloadPack() {
        let restoreAdded = detail?.isAdded == true
        guard !busy, restoreAdded || detail?.detail?.eligible == true else { return }
        downloading = true
        cacheRemovalFailed = false
        Task {
            let (status, bundle) = await workspace.downloadStickerPack(pack.id, restoreAdded: restoreAdded)
            downloadStatus = status
            if let bundle, workspace.phase == .connected { cached = bundle }
            downloading = false
        }
    }



    private func change(added: Bool) {
        guard !busy else { return }
        mutating = true
        Task {
            status = await workspace.changeStickerLibrary(.pack(pack.id, added: added))
            await load()
            mutating = false
        }
    }

    private func previewPackEntry(_ entry: StickerPackEntry) async {
        previewEntry = entry
        previewFrames = nil
        loadingPreview = true
        defer { loadingPreview = false }
        if let bytes = try? await StickerTileLoader.shared.fetchBytes(
            workspace: workspace,
            id: entry.id,
            pack: pack.id,
            restoreAdded: detail?.isAdded == true
        ), let frames = try? await StickerFrames.presentation(bytes, maxDisplayEdge: 180) {
            previewFrames = frames
        }
    }

    private func selectEntry(_ entry: StickerPackEntry) async {
        if let bytes = try? await StickerTileLoader.shared.fetchBytes(
            workspace: workspace,
            id: entry.id,
            pack: pack.id,
            restoreAdded: true
        ), let outgoing = try? await OutgoingSticker.prepare(bytes) {
            select(outgoing)
            dismiss()
        } else {
            await previewPackEntry(entry)
        }
    }
}

struct PackArchiveThumbnail: View {
    let bytes: Data
    let edge: CGFloat
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Image(systemName: "face.smiling").foregroundStyle(.teal) }
        }
        .frame(width: edge, height: edge)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .task(id: bytes) {
            let thumbnail = await Task.detached {
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 100
                ] as CFDictionary)
            }.value
            if !Task.isCancelled { image = thumbnail }
        }
    }
}

/// Coordinates bounded concurrent sticker tile downloads and coalesces pack archive
/// fallbacks when individual pack item previews fail (matching PR #780).
@MainActor
final class StickerTileLoader {
    static let shared = StickerTileLoader()
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var packDownloads: [String: Task<StickerPackBundle?, Never>] = [:]
    private var memoryCache: [String: Data] = [:]
    private var memoryCacheBytes = 0
    private var packIconCache: [String: Data] = [:]

    func cachedBytes(id: String) -> Data? {
        memoryCache[id]
    }

    func cachedPackIcon(pack: String) -> Data? {
        packIconCache[pack]
    }

    func fetchPackIcon(workspace: NativeWorkspace, pack: String) async throws -> Data {
        if let hit = packIconCache[pack] { return hit }
        await acquireSlot()
        defer { releaseSlot() }
        if let hit = packIconCache[pack] { return hit }
        let bytes = try await workspace.libraryPackIcon(pack: pack)
        if packIconCache.count >= 120 {
            packIconCache.removeAll(keepingCapacity: true)
        }
        packIconCache[pack] = bytes
        return bytes
    }

    func fetchBytes(workspace: NativeWorkspace, id: String, pack: String?, restoreAdded: Bool) async throws -> Data {
        if let hit = memoryCache[id] { return hit }
        await acquireSlot()
        defer { releaseSlot() }
        if let hit = memoryCache[id] { return hit }
        do {
            let bytes = try await fetchLibraryStickerWithRetry(workspace: workspace, id: id, pack: pack)
            storeInMemory(id: id, bytes: bytes)
            return bytes
        } catch {
            guard let pack else { throw error }
            if let bundle = await coalescedPackDownload(workspace: workspace, pack: pack, restoreAdded: restoreAdded),
               let entry = bundle.entries.first(where: { $0.id == id }) {
                let orig = bundle.original(entry)
                if !orig.isEmpty {
                    storeInMemory(id: id, bytes: orig)
                    return orig
                }
            }
            throw error
        }
    }

    private func fetchLibraryStickerWithRetry(workspace: NativeWorkspace, id: String, pack: String?) async throws -> Data {
        do {
            return try await workspace.librarySticker(id: id, pack: pack)
        } catch let failure as StickerReadFailure where failure.issue.shouldRetry {
            try await Task.sleep(for: .milliseconds(300))
            return try await workspace.librarySticker(id: id, pack: pack)
        }
    }

    private func coalescedPackDownload(workspace: NativeWorkspace, pack: String, restoreAdded: Bool) async -> StickerPackBundle? {
        if let existing = packDownloads[pack] {
            return await existing.value
        }
        let task = Task<StickerPackBundle?, Never> {
            if let local = await workspace.cachedStickerPack(pack) {
                return local
            }
            let (_, bundle) = await workspace.downloadStickerPack(pack, restoreAdded: restoreAdded)
            return bundle
        }
        packDownloads[pack] = task
        let result = await task.value
        packDownloads.removeValue(forKey: pack)
        return result
    }

    private func storeInMemory(id: String, bytes: Data) {
        if let existing = memoryCache.removeValue(forKey: id) {
            memoryCacheBytes = max(0, memoryCacheBytes - existing.count)
        }
        if memoryCache.count >= 120 || memoryCacheBytes + bytes.count > 48 * 1024 * 1024 {
            memoryCache.removeAll(keepingCapacity: true)
            memoryCacheBytes = 0
        }
        if bytes.count <= 16 * 1024 * 1024 {
            memoryCache[id] = bytes
            memoryCacheBytes += bytes.count
        }
    }

    func clearMemory() {
        memoryCache.removeAll()
        memoryCacheBytes = 0
        packIconCache.removeAll()
    }

    private func acquireSlot() async {
        if activeCount < 4 {
            activeCount += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

@MainActor
struct StickerPackIconView: View {
    let workspace: NativeWorkspace
    let packID: String
    let hasIcon: Bool
    var size: CGFloat = 32

    @State private var frames: StickerFrames?

    var body: some View {
        Group {
            if let frames {
                AnimatedSticker(frames: frames, animated: false)
            } else {
                Image(systemName: "face.smiling")
                    .font(.system(size: size * 0.55))
                    .foregroundStyle(.teal)
            }
        }
        .frame(width: size, height: size)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: packID) {
            guard hasIcon else { return }
            if let hit = StickerTileLoader.shared.cachedPackIcon(pack: packID),
               let decoded = try? await StickerFrames.presentation(hit, maxDisplayEdge: 120) {
                frames = decoded
                return
            }
            if let bytes = try? await StickerTileLoader.shared.fetchPackIcon(workspace: workspace, pack: packID),
               let decoded = try? await StickerFrames.presentation(bytes, maxDisplayEdge: 120),
               !Task.isCancelled {
                frames = decoded
            }
        }
    }
}

@MainActor
struct StickerGridTile: View {
    let workspace: NativeWorkspace
    let id: String
    let pack: String?
    let restoreAdded: Bool

    @State private var frames: StickerFrames?
    @State private var failed = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.secondary.opacity(0.08))
            if let frames {
                AnimatedSticker(frames: frames)
                    .padding(4)
            } else if failed {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: id) {
            if let cached = StickerTileLoader.shared.cachedBytes(id: id),
               let decoded = try? await StickerFrames.presentation(cached, maxDisplayEdge: 160) {
                frames = decoded
                return
            }
            do {
                let bytes = try await StickerTileLoader.shared.fetchBytes(
                    workspace: workspace,
                    id: id,
                    pack: pack,
                    restoreAdded: restoreAdded
                )
                let decoded = try await StickerFrames.presentation(bytes, maxDisplayEdge: 160)
                if !Task.isCancelled { frames = decoded }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

@MainActor
struct StickerLibraryAssetPanel: View {
    let workspace: NativeWorkspace
    let id: String
    let pack: String?
    let select: (OutgoingSticker) -> Void
    var cached: Data? = nil
    var canSelect = true
    var restoreAdded = false
    @Environment(\.dismiss) private var dismiss
    @State private var frames: StickerFrames?
    @State private var draft: OutgoingSticker?
    @State private var failed = false
    @State private var retry = 0
    @State private var failureLog: DownloadDiagnostic?

    var body: some View {
        VStack(spacing: 16) {
            if let frames {
                AnimatedSticker(frames: frames).frame(maxWidth: 220, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 16)).accessibilityLabel("表情预览")
                if let draft, canSelect {
                    Button("选用此表情") { select(draft); dismiss() }
                        .buttonStyle(.borderedProminent).frame(minHeight: 44)
                } else {
                    Text(canSelect ? AppLanguage.text("此格式可查看，不能作为表情发送。") : AppLanguage.text("本机预览 · 尚未确认当前发送权限"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if failed {
                Button("重新加载表情") { retry += 1 }.buttonStyle(.bordered)
                if let failureLog { DownloadLogButton(diagnostic: failureLog) }
            } else { ProgressView("正在获取表情…") }
        }
        .padding()
        .navigationTitle("表情预览")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: retry) {
            failed = false
            failureLog = nil
            var stage = DownloadDiagnostic.Stage.request
            do {
                let bytes: Data
                if let cached {
                    guard workspace.phase == .connected, AttachedSticker.identity(cached) == id else {
                        throw StickerIssue.unsupported
                    }
                    bytes = cached
                } else {
                    bytes = try await StickerTileLoader.shared.fetchBytes(
                        workspace: workspace,
                        id: id,
                        pack: pack,
                        restoreAdded: restoreAdded
                    )
                }
                stage = .decode
                let presented = try await StickerFrames.presentation(bytes)
                let outgoing = try? await OutgoingSticker.prepare(bytes)
                guard !Task.isCancelled, workspace.phase == .connected else { return }
                frames = presented
                draft = outgoing
            } catch {
                if !Task.isCancelled {
                    failed = true
                    failureLog = .init(.sticker, error: error, stage: stage)
                }
            }
        }
        .onChange(of: workspace.phase) { _, phase in
            if phase != .connected { frames = nil; draft = nil; failed = true }
        }
    }
}
