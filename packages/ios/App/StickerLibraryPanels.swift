import SwiftUI
import ImageIO

@MainActor
struct StickerLibraryPanel: View {
    let workspace: NativeWorkspace
    let select: (OutgoingSticker) -> Void
    @State private var tab: Tab = .saved
    @State private var data: StickerLibraryResult?
    @State private var message: String?
    @State private var status: StickerLibraryOutcome?
    @State private var pendingRemoval: String?
    @State private var mutating = false
    @State private var loadingMore = false

    private enum Tab: String, CaseIterable, Identifiable {
        case saved = "收藏", added = "已添加", catalog = "发现"
        var id: Self { self }
    }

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
        .task(id: tab) { data = nil; status = nil; await load() }
        .onChange(of: workspace.phase) { _, phase in
            if phase != .connected { data = nil; message = String(localized: "账户已断开。") }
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
            Button(String(localized: "取消"), role: .cancel) { pendingRemoval = nil }
        }
    }

    @ViewBuilder private func saved(_ ids: [String]) -> some View {
        if ids.isEmpty {
            ContentUnavailableView("还没有收藏表情", systemImage: "heart",
                                   description: Text("可以从会话里的表情预览中收藏。"))
        } else {
            Section("按微信收藏顺序") {
                ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                    NavigationLink {
                        StickerLibraryAssetPanel(workspace: workspace, id: id, pack: nil, select: select)
                    } label: {
                        Label(String(localized: "stickers.index", defaultValue: "表情 \(index + 1)"), systemImage: "face.smiling")
                    }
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
                        Button(role: .destructive) { pendingRemoval = id } label: { Label(String(localized: "从收藏移除"), systemImage: "heart.slash") }
                    }
                    .disabled(mutating)
                }
            }
        }
    }

    @ViewBuilder private func packs(_ rows: [StickerPackRow], complete: Bool) -> some View {
        if rows.isEmpty {
            ContentUnavailableView("暂时没有表情包", systemImage: "square.stack")
        } else {
            Section(tab == .added ? String(localized: "已添加的表情包") : String(localized: "目录精选")) {
                ForEach(rows) { row in
                    NavigationLink {
                        StickerPackPanel(workspace: workspace, pack: row, select: select)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.displayTitle).font(.headline)
                            if !row.caption.isEmpty { Text(row.caption).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(mutating)
                }
            }
        }
        if !complete && tab == .catalog {
            Button(loadingMore ? String(localized: "正在加载…") : String(localized: "加载更多表情包")) {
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
        } catch {
            guard !Task.isCancelled, current == tab else { return }
            data = nil
            message = String(localized: "未能读取微信表情库，可下拉重试。")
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
            message = String(localized: "无法继续读取目录，请刷新后重试。")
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
private struct StickerPackPanel: View {
    let workspace: NativeWorkspace
    let pack: StickerPackRow
    let select: (OutgoingSticker) -> Void
    @Environment(\.scenePhase) private var scene
    @State private var detail: StickerLibraryResult?
    @State private var failed = false
    @State private var mutating = false
    @State private var ask = false
    @State private var status: StickerLibraryOutcome?

    @State private var cached: StickerPackBundle?
    @State private var downloadStatus: StickerPackDownloadStatus?
    @State private var downloading = false
    @State private var askCacheRemoval = false
    @State private var cacheRemovalFailed = false
    @State private var askExport = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportRequest = UUID()
    @State private var stagedExport: StickerPackExport?
    @State private var exportMessage: String?

    private var busy: Bool { mutating || downloading || exportTask != nil || stagedExport != nil }
    private var idsMatch: Bool {
        guard let cached, let live = detail?.entries else { return false }
        return cached.entries.map(\.id) == live.map(\.id)
    }
    private var canExport: Bool {
        workspace.phase == .connected && detail?.detail?.eligible == true && idsMatch
    }

    var body: some View {
        List {
            Section {
                Text(pack.displayTitle).font(.title3.weight(.semibold))
                if !pack.caption.isEmpty { Text(pack.caption).font(.subheadline).foregroundStyle(.secondary) }
            }
            archiveSection
            if let status { Text(status.title).font(.caption).foregroundStyle(.secondary) }
            if let detail {
                if detail.detail?.eligible == true, let isAdded = detail.isAdded {
                    Section {
                        Button(role: isAdded ? .destructive : nil) { ask = true } label: {
                            Label(isAdded ? String(localized: "从微信移除") : String(localized: "免费添加到微信"), systemImage: isAdded ? "minus.circle" : "plus.circle")
                        }
                        .disabled(busy)
                    }
                    .alert(isAdded ? String(localized: "移除此表情包？") : String(localized: "添加这个免费表情包？"),
                                        isPresented: $ask) {
                        Button(isAdded ? String(localized: "移除") : String(localized: "免费添加"), role: isAdded ? .destructive : nil) {
                            change(added: !isAdded)
                        }
                        Button("取消", role: .cancel) {}
                    }
                } else {
                    Text("此表情包不可在这里添加或移除。").font(.caption).foregroundStyle(.secondary)
                }
                if cached == nil || !idsMatch {
                    let entries = detail.entries ?? []
                    Section(String(localized: "stickers.pack.contents", defaultValue: "内容 · \(entries.count)")) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if entry.isLoadable {
                                NavigationLink {
                                    StickerLibraryAssetPanel(workspace: workspace, id: entry.id, pack: pack.id, select: select)
                                } label: { Label(String(localized: "stickers.index", defaultValue: "表情 \(index + 1)"), systemImage: "face.smiling") }
                                .disabled(busy)
                            } else {
                                Label(String(localized: "stickers.index", defaultValue: "表情 \(index + 1)"), systemImage: "face.smiling")
                                    .foregroundStyle(.secondary)
                            }
                        }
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
            if phase != .connected { detail = nil; cached = nil; failed = true; cancelExport() }
        }
        .onChange(of: scene) { if scene == .background { cancelExport() } }
        .onDisappear { if exportTask != nil { cancelExport() } }
        .refreshable { await load() }
        .alert("导出这个免费表情包？", isPresented: $askExport) {
            Button("准备 ZIP") { startExport() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("以 GIF 和索引文件保存到你选的目录。导出使用已校验的本机缓存，不会重新领取或添加表情。")
        }
        .sheet(item: $stagedExport) { output in
            if output.ready, canExport {
                VerifiedAttachmentExporter(file: output.file) { saved in
                    if saved {
                        let receipt = output.receipt
                        exportMessage = receipt.exported == receipt.total
                            ? String(localized: "stickers.export.complete", defaultValue: "已导出 \(receipt.exported) 个 GIF。")
                            : String(localized: "stickers.export.partial", defaultValue: "已导出 \(receipt.exported)/\(receipt.total) 个 GIF，未导出的项目已记录在索引。")
                    }
                    stagedExport = nil
                }
            } else {
                ContentUnavailableView("导出副本已不可用", systemImage: "lock")
            }
        }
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
                            Text(String(localized: "stickers.pack.cached", defaultValue: "已下载 · \(cached.entries.count) 个表情")).font(.headline)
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
                    if exportTask != nil {
                        ProgressView("正在生成并校验 ZIP…")
                        Button("取消导出", role: .cancel) { cancelExport() }
                    } else if canExport {
                        Button { askExport = true } label: {
                            Label("将表情导出为 GIF", systemImage: "square.and.arrow.up")
                                .frame(minHeight: 44)
                        }
                        .disabled(busy)
                    }
                    if let exportMessage { Text(exportMessage).font(.caption).foregroundStyle(.secondary) }
                    if cacheRemovalFailed { Text("无法清除该缓存，请重试。").font(.caption) }
                } else if downloading {
                    ProgressView("正在下载并校验整包…")
                } else if detail?.detail?.eligible == true {
                    Button { downloadPack() } label: {
                        Label(downloadStatus == .resumeAvailable ? String(localized: "继续下载") : String(localized: "下载整包"),
                              systemImage: "arrow.down.circle")
                    }
                    .disabled(busy)
                    Text("下载会领取可用的免费素材，但不会自动添加到微信。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let downloadStatus, downloadStatus != .ready {
                    Text(downloadStatus.title).font(.caption).foregroundStyle(.secondary)
                    if let diagnostic = downloadStatus.downloadDiagnostic { DownloadLogButton(diagnostic: diagnostic) }
                }
            }
            if let cached {
                Section("本机表情") {
                    ForEach(Array(cached.entries.enumerated()), id: \.element.id) { index, entry in
                        NavigationLink {
                            StickerLibraryAssetPanel(
                                workspace: workspace, id: entry.id, pack: pack.id, select: select,
                                cached: cached.original(entry), canSelect: idsMatch && detail?.isAdded == true
                            )
                        } label: {
                            HStack(spacing: 10) {
                                PackArchiveThumbnail(bytes: cached.thumbnail(entry), edge: 44)
                                Text(entry.caption.isEmpty ? String(localized: "stickers.index", defaultValue: "表情 \(index + 1)") : entry.caption)
                            }
                        }
                        .disabled(busy)
                    }
                }
            }
        }
    }

    private func downloadPack() {
        guard !busy else { return }
        downloading = true
        cacheRemovalFailed = false
        Task {
            let (status, bundle) = await workspace.downloadStickerPack(pack.id)
            downloadStatus = status
            if let bundle, workspace.phase == .connected { cached = bundle }
            downloading = false
        }
    }

    private func startExport() {
        guard !busy, canExport, scene == .active, let cached else { return }
        let request = UUID()
        exportRequest = request
        exportMessage = nil
        exportTask = Task {
            defer { if request == exportRequest { exportTask = nil } }
            do {
                let output = try await workspace.exportStickerPack(pack.id, name: pack.title, operation: cached.operation)
                guard request == exportRequest, !Task.isCancelled, scene == .active, canExport,
                      self.cached?.operation == cached.operation else { return }
                stagedExport = output
            } catch {
                if request == exportRequest, !Task.isCancelled {
                    exportMessage = String(localized: "暂时无法生成 GIF 压缩包。请检查本机存储或重新校验缓存。")
                }
            }
        }
    }

    private func cancelExport() {
        exportRequest = UUID()
        exportTask?.cancel()
        exportTask = nil
        stagedExport = nil
        askExport = false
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
}

private struct PackArchiveThumbnail: View {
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

@MainActor
private struct StickerLibraryAssetPanel: View {
    let workspace: NativeWorkspace
    let id: String
    let pack: String?
    let select: (OutgoingSticker) -> Void
    var cached: Data? = nil
    var canSelect = true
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
                    Text(canSelect ? String(localized: "此格式可查看，不能作为 GIF 表情发送。") : String(localized: "本机预览 · 尚未确认当前发送权限"))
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
                    bytes = try await workspace.librarySticker(id: id, pack: pack)
                }
                stage = .decode
                let result = try await Task.detached {
                    (try StickerFrames.decode(bytes, onlyGIF: false), try? OutgoingSticker(bytes))
                }.value
                guard !Task.isCancelled, workspace.phase == .connected else { return }
                frames = result.0
                draft = result.1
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
