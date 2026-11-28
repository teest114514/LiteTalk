import SwiftUI

@MainActor
struct ConversationMediaShelf<Destination: View>: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace?
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination

    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var filter = LocalArchiveReader.MediaFilter.all
    @State private var query = ""
    @State private var reader: LocalArchiveReader?
    @State private var items: [LocalArchiveReader.MediaItem] = []
    @State private var next: String?
    @State private var error: String?
    @State private var visible = false
    @State private var selection: Selection?
    @State private var choosingBatch = false
    @State private var checked: [String] = []
    @State private var batch: BatchReview?
    @State private var jump: Origin?

    private struct BatchReview: Identifiable {
        let id = UUID()
        let results: [LocalArchiveReader.MediaLookup]
        let titles: [String: String]
    }

    private struct Selection {
        let item: LocalArchiveReader.MediaItem
        let claim: LocalArchiveReader.Preview
    }

    private struct Origin: Hashable {
        let chat: Chat
        let key: MessageKey
    }

    private var permitted: Bool {
        scene == .active && store.canReadLocalThread(chat.id) &&
            (workspace.map { $0.receptionState != nil && $0.canSelectArchive(in: store) } ?? true)
    }

    private var grid: Bool {
        !typeSize.isAccessibilitySize && [.image, .video, .sticker].contains(filter)
    }

    var body: some View {
        Group {
            if !permitted {
                ContentUnavailableView(String(localized: "会话媒体不可查看"), systemImage: "lock",
                                       description: Text(String(localized: "请确认当前账户和会话仍可读取。")))
            } else if let reader, reader.isAuthorized {
                shelf(reader)
                    .searchable(text: $query, prompt: String(localized: "搜索文件名或链接标题"))
            } else {
                ContentUnavailableView(String(localized: "暂无会话媒体"), systemImage: "photo.on.rectangle.angled",
                                       description: error.map { Text($0) })
            }
        }
        .navigationTitle(String(localized: "聊天文件与媒体"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if permitted, reader != nil, !items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(choosingBatch ? String(localized: "取消多选") : String(localized: "多选")) {
                        if choosingBatch { clearBatch() }
                        else { choosingBatch = true }
                    }
                }
            }
        }
        .navigationDestination(item: $jump) { origin in
            if permitted, store.localReadMessage(origin.key, thread: chat.id) != nil {
                destination(origin.chat, origin.key)
            } else {
                ContentUnavailableView(String(localized: "原消息已不可查看"), systemImage: "scope")
            }
        }
        .onAppear { visible = true; open() }
        .onDisappear { visible = false; revoke() }
        .onChange(of: permitted) { _, allowed in
            if allowed && visible { open() }
            else { revoke() }
        }
        .onChange(of: query) { clearBatch(); reload() }
        .onChange(of: filter) { clearBatch(); reload() }
        .onChange(of: reader?.recalls) { old, current in
            guard old != nil, current != nil, permitted else { return }
            if let selection, reader?.permitsPreview(selection.claim) != true { self.selection = nil }
            clearBatch()
            reload()
        }
        .sheet(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            if let selection, let reader {
                preview(selection, reader: reader)
            }
        }
        .sheet(item: $batch) { review in
            batchReview(review)
        }
    }

    private func shelf(_ reader: LocalArchiveReader) -> some View {
        let origins = reader.visibleOrigins(items.map(\.id))
        let current = items.filter { origins[$0.id] != nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: store.currentTitle(chat)).font(.title3.weight(.semibold))
                    Text(String(localized: "只查看已同步到这台 iPhone 的媒体。浏览列表不会下载。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                filterBar
                if let error {
                    Label(error, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
                    Button(String(localized: "重新查看")) { reload() }.buttonStyle(.bordered)
                }
                if current.isEmpty && error == nil {
                    ContentUnavailableView(String(localized: "没有匹配的媒体"), systemImage: filter.symbol)
                } else if grid {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 114), spacing: 10)], spacing: 10) {
                        ForEach(current) { item in
                            if let origin = origins[item.id] { entry(item, origin: origin, reader: reader) }
                        }
                    }
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(current) { item in
                            if let origin = origins[item.id] { entry(item, origin: origin, reader: reader) }
                        }
                    }
                }
                if next != nil {
                    Button(String(localized: "显示更早的媒体")) { reload(more: true) }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .padding()
        }
        .refreshable { clearBatch(); reload() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if choosingBatch {
                HStack {
                    Text(String(localized: "media.shelf.selected", defaultValue: "已选 \(checked.count)/\(LocalArchiveReader.MediaLookup.limit)"))
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        inspectBatch(reader)
                    } label: {
                        Label(String(localized: "查看媒体状态"), systemImage: "list.bullet.clipboard")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(checked.isEmpty)
                }
                .padding(.horizontal).padding(.vertical, 7)
                .background(.regularMaterial)
            }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(LocalArchiveReader.MediaFilter.allCases) { choice in
                    Button {
                        filter = choice
                    } label: {
                        Label(choice.title, systemImage: choice.symbol)
                            .font(.subheadline.weight(filter == choice ? .semibold : .regular))
                            .padding(.horizontal, 11)
                            .frame(minHeight: 44)
                            .foregroundStyle(filter == choice ? Color.teal : Color.primary)
                            .background(filter == choice ? Color.teal.opacity(0.14) : Color.secondary.opacity(0.10),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == choice ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityLabel(String(localized: "媒体类型"))
    }

    @ViewBuilder private func entry(_ item: LocalArchiveReader.MediaItem, origin: (Chat, MessageKey),
                                    reader: LocalArchiveReader) -> some View {
        if choosingBatch {
            let selected = checked.contains(item.id)
            Button {
                if selected { checked.removeAll { $0 == item.id } }
                else if checked.count < LocalArchiveReader.MediaLookup.limit { checked.append(item.id) }
            } label: {
                tile(item, key: origin.1)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(selected ? Color.teal : Color.secondary)
                            .padding(5)
                            .background(.regularMaterial, in: Circle())
                            .padding(5)
                            .accessibilityHidden(true)
                    }
            }
            .buttonStyle(.plain)
            .disabled(!selected && checked.count >= LocalArchiveReader.MediaLookup.limit)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(selected ? String(localized: "从批量检查中移除") : String(localized: "添加到批量检查"))
        } else if item.previewKind != nil {
            Button { inspect(item, reader: reader) } label: { tile(item, key: origin.1) }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "打开预览或下载选项"))
                .contextMenu {
                    Button {
                        guard permitted, self.reader === reader,
                              let current = reader.original(item.id), current.1 == origin.1 else { return }
                        jump = .init(chat: current.0, key: current.1)
                    } label: {
                        Label(String(localized: "定位原消息"), systemImage: "scope")
                    }
                }
        } else {
            NavigationLink { destination(origin.0, origin.1) } label: { tile(item, key: origin.1) }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "定位原消息，不标记已读"))
        }
    }

    @ViewBuilder private func tile(_ item: LocalArchiveReader.MediaItem, key: MessageKey) -> some View {
        if grid {
            VStack(alignment: .leading, spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(Color.teal.opacity(0.12))
                    if item.filter == .image, let thumb = workspace?.cachedConversationMediaImage(key, in: store) {
                        GeometryReader { proxy in
                            Image(decorative: thumb, scale: 1).resizable().scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .clipped()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    } else {
                        Image(systemName: item.filter.symbol).font(.title2).foregroundStyle(.teal)
                    }
                }
                .aspectRatio(1.2, contentMode: .fit)
                .accessibilityHidden(true)
                title(item)
            }
            .padding(8)
            .background(.background, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.secondary.opacity(0.15)))
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: 11) {
                Image(systemName: item.filter.symbol)
                    .foregroundStyle(.teal)
                    .frame(width: 40, height: 40)
                    .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                title(item)
                Spacer(minLength: 5)
                Image(systemName: "chevron.right").font(.caption.weight(.medium))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(10)
            .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .combine)
        }
    }

    private func title(_ item: LocalArchiveReader.MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: item.title).font(.subheadline.weight(.semibold)).lineLimit(grid ? 1 : 2)
            Text(item.date, format: .dateTime.month().day().hour().minute())
                .font(.caption).foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary)
    }

    private func preview(_ selected: Selection, reader: LocalArchiveReader) -> some View {
        let origins = reader.visibleOrigins(items.map(\.id))
        let previews = items.filter { $0.previewKind != nil && origins[$0.id] != nil }
        let index = previews.firstIndex { $0.id == selected.item.id }
        return ArchiveAttachmentPreview(claim: selected.claim, store: store, workspace: workspace) {
            permitted && self.reader === reader && selection?.claim.id == selected.claim.id &&
                reader.permitsPreview(selected.claim)
        }
        .id(selected.claim.id)
        .safeAreaInset(edge: .bottom) {
            if permitted, let index, previews.count > 1 {
                HStack {
                    Button {
                        if index > 0 { inspect(previews[index - 1], reader: reader) }
                    } label: { Label(String(localized: "上一项"), systemImage: "chevron.left") }
                    .disabled(index == 0)
                    Spacer()
                    Text("\(index + 1) / \(previews.count)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        if index + 1 < previews.count { inspect(previews[index + 1], reader: reader) }
                    } label: { Label(String(localized: "下一项"), systemImage: "chevron.right") }
                    .disabled(index + 1 == previews.count)
                }
                .padding(.horizontal)
                .frame(minHeight: 46)
                .background(.regularMaterial)
            }
        }
    }

    private func inspect(_ item: LocalArchiveReader.MediaItem, reader: LocalArchiveReader) {
        guard permitted, reader === self.reader, let claim = reader.preparePreview(item.id) else {
            error = String(localized: "原消息已不可预览。")
            selection = nil
            reload()
            return
        }
        selection = .init(item: item, claim: claim)
    }

    private func inspectBatch(_ reader: LocalArchiveReader) {
        guard permitted, self.reader === reader, choosingBatch, !checked.isEmpty else { return }
        let selected = Set(checked)
        let titles = Dictionary(items.lazy.filter { selected.contains($0.id) }.map { ($0.id, $0.title) },
                                uniquingKeysWith: { first, _ in first })
        do {
            batch = .init(results: try reader.mediaBatch(checked), titles: titles)
            error = nil
        } catch {
            self.error = String(localized: "媒体范围已变化，请重新选择。")
            clearBatch()
        }
    }

    private func batchReview(_ review: BatchReview) -> some View {
        NavigationStack {
            Group {
                if permitted, reader?.isAuthorized == true {
                    List {
                        Section {
                            LabeledContent(String(localized: "检查项目"), value: String(localized: "media.items.count", defaultValue: "\(review.results.count) 项"))
                            LabeledContent(String(localized: "有已校验副本"), value: String(localized: "media.items.count", defaultValue: "\(review.results.filter { $0.media?.state == .ready }.count) 项"))
                        } footer: {
                            Text(String(localized: "只查询状态，不下载、保存或标记已读。「可下载」表示消息中有可用版本，不保证服务器仍保留文件。"))
                        }
                        Section(String(localized: "逐项状态")) {
                            ForEach(review.results) { row in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(verbatim: review.titles[row.messageId] ?? String(localized: "媒体"))
                                            .font(.subheadline.weight(.semibold)).lineLimit(2)
                                        Spacer(minLength: 8)
                                        Text((row.media?.state ?? .unavailable).shelfTitle)
                                            .font(.footnote.weight(.medium))
                                            .foregroundStyle(row.media?.state == .ready ? Color.teal : .secondary)
                                    }
                                    ForEach(row.media?.copies ?? []) { copy in
                                        LabeledContent(copy.variant.shelfTitle, value: copy.state.shelfTitle)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(String(localized: "媒体状态已不可查看"), systemImage: "lock")
                }
            }
            .navigationTitle(String(localized: "批量媒体状态"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(String(localized: "完成")) { batch = nil } }
            }
        }
        .privacySensitive()
    }

    private func clearBatch() {
        choosingBatch = false
        checked = []
        batch = nil
    }

    private func open() {
        guard permitted, reader == nil else { return }
        if let workspace {
            reader = workspace.localArchive(in: store, threads: [chat.id])
        } else {
            reader = LocalArchiveReader(store: store, threads: [chat.id]) { true }
        }
        if reader != nil { reload() }
    }

    private func reload(more: Bool = false) {
        guard permitted, let reader, reader.isAuthorized, !more || next != nil else { return }
        error = nil
        if !more { items = []; next = nil }
        do {
            let page = try reader.conversationMedia(in: chat.id, filter: filter, query: query,
                                                    cursor: more ? next : nil)
            items += page.items
            next = page.nextCursor
        } catch LocalArchiveReader.Issue.invalidQuery {
            next = nil
            error = String(localized: "搜索词过长，请缩短后重试。")
        } catch {
            next = nil
            self.error = String(localized: "媒体页已变化，请重新查看。")
        }
    }

    private func revoke() {
        clearBatch()
        selection = nil
        reader?.revoke()
        reader = nil
        items = []
        next = nil
        error = nil
    }
}

private extension LocalMediaStatus.State {
    var shelfTitle: String {
        switch self {
        case .ready: String(localized: "本机已校验")
        case .verifying: String(localized: "正在校验")
        case .downloading: String(localized: "正在下载")
        case .queued: String(localized: "排队中")
        case .offered: String(localized: "可下载")
        case .unavailable: String(localized: "暂不可用")
        case .connectionLimit: String(localized: "已达本次下载额度")
        case .unsupported: String(localized: "无可用版本")
        case .notAttachment: String(localized: "无附件")
        case .recalled: String(localized: "已撤回")
        }
    }
}

private extension LocalMediaStatus.Variant {
    var shelfTitle: String {
        switch self {
        case .file: String(localized: "原文件")
        case .originalImage: String(localized: "原图")
        case .standardImage: String(localized: "标准图片")
        case .thumbnail: String(localized: "缩略图")
        case .originalPreview: String(localized: "原图预览")
        case .standardVideo: String(localized: "标准视频")
        case .originalVideo: String(localized: "原始视频")
        case .voice: String(localized: "解码音频")
        case .voiceEncoded: String(localized: "原始语音")
        case .sticker: String(localized: "表情")
        case .stickerThumbnail: String(localized: "表情缩略图")
        case .channels: String(localized: "视频号视频")
        case .channelsCover: String(localized: "视频号封面")
        }
    }
}
