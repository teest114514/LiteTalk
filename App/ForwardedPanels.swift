import ChatCore
import AVKit
import SwiftUI

struct ForwardedSelection: Identifiable {
    let id: MessageKey
}

struct PlainForwardSelection: Identifiable {
    let id: MessageKey
    let scope: UUID
    let candidates: [MessageKey]
}

@MainActor
struct PlainForwardPanel: View {
    let selection: PlainForwardSelection
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<MessageKey>
    @State private var choosingRecipient = false
    @State private var search = ""
    @State private var mode: ManualForwardMode = .separate
    @State private var title = "聊天记录"
    @State private var note = ""
    @State private var review: MessageForwardReview?
    @State private var busy = false
    @State private var ended = false
    @State private var notice: String?

    init(selection: PlainForwardSelection, store: DemoStore, workspace: NativeWorkspace) {
        self.selection = selection; self.store = store; self.workspace = workspace
        _selected = State(initialValue: [selection.id])
        if let row = store.localReadMessage(selection.id, thread: selection.id.threadID), (store.reviewedMedia(row) != nil || row.forwardRich?.separate == false) {
            _mode = State(initialValue: .combine)
        }
    }
    private var visible: Bool {
        scenePhase == .active && UIApplication.shared.isProtectedDataAvailable &&
            workspace.foregroundInboxScope(store: store) == selection.scope
    }
    private var permitted: Bool { visible && !ended && workspace.interactiveSendScope(store: store) == selection.scope }

    var body: some View {
        NavigationStack {
            Group {
                if !visible { ContentUnavailableView("转发已关闭", systemImage: "lock") }
                else if let notice { ContentUnavailableView(notice, systemImage: "arrowshape.turn.up.right") }
                else if busy { ProgressView("正在转发…") }
                else if let review {
                    if store.permitsMessageForward(review) { confirmation(review) }
                    else { ContentUnavailableView("原消息或收件人已变更，请重新选择。", systemImage: "lock") }
                }
                else if choosingRecipient { recipients }
                else { selectionForm }
            }
            .navigationTitle("转发消息")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { ended = true; dismiss() } } }
            .interactiveDismissDisabled(busy)
        }
        .onDisappear { ended = true }
    }

    private var includesMedia: Bool {
        selected.contains { key in
            store.localReadMessage(key, thread: key.threadID).flatMap { store.reviewedMedia($0) } != nil
        }
    }

    private var requiresCombine: Bool {
        selected.contains { key in store.localReadMessage(key,thread:key.threadID)?.forwardRich?.separate == false }
    }

    private var selectionForm: some View {
        Form {
            Section("选择当前窗口中的消息（最多 100 条）") {
                ForEach(selection.candidates, id: \.self) { key in
                    if let row = store.localReadMessage(key, thread: selection.id.threadID), let body = store.forwardCandidateLabel(row) {
                        Button {
                            if selected.contains(key) { selected.remove(key) } else if selected.count < 100 { selected.insert(key) }
                        } label: {
                            HStack { Image(systemName: selected.contains(key) ? "checkmark.circle.fill" : "circle"); Text(verbatim: body).lineLimit(3) }
                        }
                    }
                }
            }
            Picker("转发方式", selection: $mode) {
                Text("逐条转发").tag(ManualForwardMode.separate)
                Text("合并转发").tag(ManualForwardMode.combine)
            }.pickerStyle(.segmented)
            if requiresCombine && mode == .separate { Text("所选应用卡片只能以公开内容收入合并转发，请选择合并转发。").font(.caption) }
            if includesMedia { Text(mode == .combine ? "合并卡片只包含可分享的媒体。" : "逐条发送会读取完整媒体，未缓存时需要下载。图片和视频按本机发送格式处理，不会用缩略图或单帧替代原内容。").font(.caption) }
            if mode == .combine { TextField("聊天记录标题", text: $title) }
            TextField("附言（选填，最后单独发送）", text: $note, axis: .vertical)
            Button("选择收件人") { choosingRecipient = true }
                .disabled(selected.isEmpty || !permitted || (requiresCombine && mode == .separate) || note.utf8.count > MessageForwardReview.textLimit || (mode == .combine && !MessageForwardReview.validTitle(title)))
        }
    }

    private var recipients: some View {
        List {
            Button("返回选择消息") { choosingRecipient = false }
            ForEach(store.directoryMatches(search, includeFileTransfer: true).filter {
                $0.id != selection.id.threadID && store.canReadLocalThread($0.id) && !PrivateThread(account: workspace.account, peer: $0.id).enabled
            }) { chat in
                Button {
                    guard permitted else { return }
                    let keys = selection.candidates.filter { selected.contains($0) }
                    guard keys.count == selected.count else { notice = "部分消息已不在当前选择中。"; return }
                    review = store.reviewMessageForward(keys: keys, to: chat.id, mode: mode, title: title, note: note)
                    if review == nil { notice = "未发送。所选消息或收件人已不可用，或其中有内容不支持此转发方式。" }
                } label: {
                    VStack(alignment: .leading) { Text(verbatim: store.currentTitle(chat)); Text(verbatim: chat.id).font(.caption) }
                }
            }
        }.searchable(text: $search, prompt: "搜索收件人")
    }

    private func confirmation(_ r: MessageForwardReview) -> some View {
        Form {
            Section("收件人") { Text(verbatim: r.recipientTitle); Text(verbatim: r.recipient).font(.caption) }
            if r.mode == .combine {
                Section("聊天记录标题") { Text(verbatim: r.title); Text("合并卡片包含下列发送者标识、发送时间和消息编号。").font(.caption)
                    if ConversationCategory.peerFamily(r.source) == 2 { Text(verbatim: "来源群：" + r.source).font(.caption) } }
            }
            Section(r.mode == .combine ? "合并转发" : "逐条转发") {
                ForEach(r.items, id: \.key) { item in
                    if r.mode == .combine { Text(verbatim: "\(item.name) · \(item.sender) · #\(item.key.serverOrLocalID)").font(.caption)
                        Text(Date(timeIntervalSince1970: Double(item.time)), format: .dateTime.year().month().day().hour().minute().second()).font(.caption) }
                    Text(verbatim: item.card?.detail ?? item.text)
                    if let info=item.card?.rich, ForwardRichInfo.publicFallback(info.kind) {
                        Text(info.fields["url"] == nil ? "仅作为文字收入聊天记录，不发送原应用卡片。" : "仅作为网页链接收入聊天记录，不发送原应用卡片。").font(.caption)
                    }
                    if item.card?.rich?.kind == 24 { Text("合并转发笔记仅包含标题与说明，不附带原笔记。").font(.caption) }
                    if let record = item.card?.record {
                        DisclosureGroup("查看记录中的内容与来源信息") { Text(verbatim:record.reviewedFields).font(.caption) }
                    }
                    if item.quoteID != nil {
                        if r.mode == .combine, let q = item.quote { Text(verbatim: "引用 · \(q.name) · #\(q.id)\n\(q.content)").font(.caption) }
                        else { Text("只发送回复正文，不附带引用内容。").font(.caption) }
                    }
                }
            }
            if !r.note.isEmpty { Section("附言") { Text(verbatim: r.note) } }
            Button("确认转发") { submit(r) }.disabled(busy || !permitted)
            Button("返回") { review = nil }.disabled(busy)
        }
    }
    private func submit(_ r: MessageForwardReview) {
        guard permitted, !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            let result = await store.submitMessageForward(r, permitted: { permitted }, prepareAsset: { item in
                await workspace.prepareForwardAsset(item, review: r, store: store, scope: selection.scope, allowed: { visible && !ended })
            }, submitAsset: { asset, delivery in
                await workspace.submitForwardAsset(asset, delivery: delivery, review: r, store: store, scope: selection.scope, permitted: { permitted })
            }) { intent, combined in
                await workspace.submitForward(intent, combined: combined, review: r, scope: selection.scope, store: store, permitted: { permitted })
            }
            guard visible, !ended else { return }
            if result.accepted == r.count { notice = "服务端已接受全部 \(r.count) 项。" }
            else {
                let reason = result.outcome == .rejected ? "服务端拒绝" : result.outcome == .needsReview ? "结果待核对，请勿重复发送" : "后续未提交"
                notice = "本次已确认 \(result.accepted)/\(r.count) 项；\(reason)。"
            }
        }
    }
}

struct ForwardedCardView: View {
    let record: ForwardedRecord
    @Environment(\.colorScheme) private var colorScheme

    private var previewLines: String? {
        if let summary = record.summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return summary
        }
        guard let items = record.items, !items.isEmpty else { return nil }
        return items.prefix(4).map { item in
            let sender = item.senderName ?? item.senderID ?? ""
            let body: String = switch item.dataType {
            case 2: "[图片]"
            case 4: "[视频]"
            case 3: "[语音]"
            case 8: "[文件] \(item.title ?? "")"
            case 5: "[链接] \(item.title ?? "")"
            case 17: "[聊天记录]"
            default: item.desc ?? item.title ?? ""
            }
            return sender.isEmpty ? body : "\(sender): \(body)"
        }.joined(separator: "\n")
    }

    var body: some View {
        let needsExpansion = record.needsExpansion ?? (record.protectedPacket != nil && record.text == nil)
        let cardBg = colorScheme == .dark ? Color(white: 0.17) : Color(uiColor: .secondarySystemGroupedBackground)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: record.title ?? AppLanguage.text("聊天记录"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let preview = previewLines, !preview.isEmpty {
                    Text(verbatim: preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 11)
            .padding(.bottom, 9)

            Divider().opacity(0.45)

            HStack(spacing: 6) {
                Text(AppLanguage.text("聊天记录"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if needsExpansion {
                    Text("点击加载")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.8))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(width: 236, alignment: .leading)
        .background(cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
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
                    let activeText = record.text ?? transient
                    let activeItems = activeText?.items ?? record.items
                    let activePacket = activeText?.expandedXml ?? record.expandedXml ?? record.protectedPacket
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            dateSubtitle(items: activeItems)
                            if let items = activeItems, !items.isEmpty {
                                ForwardedItemsListView(
                                    items: items,
                                    peer: key.threadID,
                                    messageID: key.serverOrLocalID,
                                    packet: activePacket,
                                    store: store,
                                    workspace: workspace
                                )
                                if activeText?.truncated == true || record.truncated {
                                    Label("记录过长，已省略部分内容", systemImage: "ellipsis.circle")
                                        .font(.footnote).foregroundStyle(.secondary)
                                        .padding(.horizontal, 16)
                                }
                            } else if let text = activeText {
                                transcript(text)
                                    .padding(.horizontal, 16)
                            } else if record.protectedPacket != nil, workspace != nil {
                                if loading {
                                    ProgressView("正在加载聊天记录…").frame(maxWidth: .infinity, minHeight: 80)
                                } else {
                                    Button(action: load) {
                                        Label(failed ? AppLanguage.text("重新加载") : AppLanguage.text("加载完整记录"), systemImage: "arrow.down.circle")
                                            .frame(maxWidth: .infinity, minHeight: 44)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .padding(.horizontal, 16)
                                }
                                if failed {
                                    Text("微信未返回完整记录，暂时无法查看。").font(.footnote).foregroundStyle(.secondary)
                                        .padding(.horizontal, 16)
                                }
                            } else {
                                Label("完整记录不可查看", systemImage: "exclamationmark.circle")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .padding(.horizontal, 16)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                    }
                    .task(id: key) {
                        if record.text == nil && transient == nil && record.protectedPacket != nil && workspace != nil {
                            load()
                        }
                    }
                } else {
                    ContentUnavailableView("记录不可查看", systemImage: "text.bubble",
                                           description: Text("原消息可能已撤回，或账户已断开。"))
                }
            }
            .navigationTitle(store.forwarded(for: key)?.title ?? AppLanguage.text("聊天记录"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .onChange(of: scene) { _, phase in
            if phase == .background { cancel() }
        }
        .onDisappear(perform: cancel)
    }

    @ViewBuilder
    private func dateSubtitle(items: [ForwardedItem]?) -> some View {
        let epochs = (items ?? []).compactMap(\.timestampEpoch).filter { $0 > 0 }
        if let first = epochs.min(), let last = epochs.max() {
            let startDate = Date(timeIntervalSince1970: TimeInterval(first))
            let endDate = Date(timeIntervalSince1970: TimeInterval(last))
            let cal = Calendar.current
            let text: String = if cal.isDate(startDate, inSameDayAs: endDate) {
                startDate.formatted(.dateTime.year().month().day())
            } else {
                "\(startDate.formatted(.dateTime.year().month().day())) - \(endDate.formatted(.dateTime.year().month().day()))"
            }
            Text(verbatim: text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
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

@MainActor
struct ForwardedItemsListView: View {
    let items: [ForwardedItem]
    let peer: String
    let messageID: String
    let packet: Data?
    let store: DemoStore
    let workspace: NativeWorkspace?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                ForwardedItemRow(
                    item: item,
                    peer: peer,
                    messageID: messageID,
                    packet: packet,
                    store: store,
                    workspace: workspace
                )
                if index + 1 < items.count {
                    Divider()
                        .opacity(0.35)
                        .padding(.leading, 62)
                }
            }
        }
    }
}

@MainActor
final class ForwardedMediaCache {
    static let shared = ForwardedMediaCache()
    private var images: [String: UIImage] = [:]
    private var order: [String] = []
    private let limit = 120

    func image(for key: String) -> UIImage? { images[key] }

    func store(_ image: UIImage, for key: String) {
        if images[key] == nil {
            order.append(key)
            if order.count > limit, let oldest = order.first {
                order.removeFirst()
                images.removeValue(forKey: oldest)
            }
        }
        images[key] = image
    }

    func clear() {
        images.removeAll()
        order.removeAll()
    }
}

private actor ForwardedMediaGate {
    static let shared = ForwardedMediaGate()
    private let maxConcurrent = 4
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else if active > 0 {
            active -= 1
        }
    }
}

@MainActor
private struct ForwardedItemRow: View {
    let item: ForwardedItem
    let peer: String
    let messageID: String
    let packet: Data?
    let store: DemoStore
    let workspace: NativeWorkspace?

    @State private var avatarImage: UIImage?
    @State private var thumbImage: UIImage?
    @State private var fullImage: UIImage?
    @State private var showFullImage = false
    @State private var loadingMedia = false
    @State private var loadingThumb = false
    @State private var loadingFullImage = false
    @State private var mediaError: String?
    @State private var downloadedFileURL: URL?
    @State private var showVideoPlayer = false
    @State private var openLinkURL: URL?

    private var senderTitle: String {
        if let name = item.senderName, !name.isEmpty { return name }
        if let id = item.senderID, let chat = store.chats.first(where: { $0.id == id }) { return chat.title }
        return item.senderID ?? "未知联系人"
    }

    private var formattedTimestamp: String? {
        if let epoch = item.timestampEpoch, epoch > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(epoch))
            return date.formatted(.dateTime.year().month().day().hour().minute())
        }
        return item.timestampText
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            avatarView
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: senderTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if let stamp = formattedTimestamp {
                        Text(verbatim: stamp)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                itemBody
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .task(id: item.path) {
            async let avatarTask: Void = loadAvatarIfNeeded()
            if (item.dataType == 2 || item.dataType == 4), (item.hasThumb || item.hasMedia), thumbImage == nil {
                await loadThumb()
                if item.dataType == 2, thumbImage == nil, fullImage == nil, item.hasMedia {
                    await loadFullImage()
                }
            }
            _ = await avatarTask
        }
        .sheet(isPresented: $showFullImage) {
            NavigationStack {
                Group {
                    if let img = fullImage ?? thumbImage {
                        ZStack(alignment: .bottom) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .padding()
                            if loadingFullImage && fullImage == nil {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在加载原图…").font(.caption)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.bottom, 16)
                            }
                        }
                    } else if loadingFullImage || loadingMedia {
                        ProgressView("正在加载原图…")
                    } else {
                        ContentUnavailableView {
                            Label("图片加载失败", systemImage: "exclamationmark.triangle")
                        } description: {
                            if let mediaError {
                                Text(verbatim: mediaError)
                            }
                        } actions: {
                            Button("重新加载") {
                                Task { await loadFullImage() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .navigationTitle("图片预览")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showFullImage = false }
                    }
                }
                .task(id: showFullImage) {
                    if showFullImage && fullImage == nil && !loadingFullImage && item.hasMedia {
                        await loadFullImage()
                    }
                }
            }
        }
        .sheet(isPresented: $showVideoPlayer) {
            if let url = downloadedFileURL {
                NavigationStack {
                    VideoPlayer(player: AVPlayer(url: url))
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle(item.title ?? "视频")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showVideoPlayer = false }
                            }
                        }
                }
            }
        }
        .fullScreenCover(item: Binding(get: { openLinkURL.map(ForwardedLinkTarget.init) },
                                      set: { if $0 == nil { openLinkURL = nil } })) { target in
            WeChatWebViewer(
                initialURL: target.url,
                accountID: workspace?.account,
                accountDisplayName: workspace?.accountDisplayName,
                resolver: workspace.map { workspace in
                    { url, reason, referer, cookie in
                        await workspace.resolveWeChatWebPage(url: url, scene: .directChat, reason: reason,
                                                             referer: referer, cookieBase64: cookie)
                    }
                }
            )
        }
    }

    @ViewBuilder
    private var avatarView: some View {
        if let avatarImage {
            Image(uiImage: avatarImage)
                .resizable()
                .scaledToFill()
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 9))
        } else if let senderID = item.senderID,
                  let existing = store.chats.first(where: { $0.id == senderID }) {
            Avatar(chat: existing, size: 34, store: store, workspace: workspace)
        } else {
            let initial = String(senderTitle.prefix(1))
            Text(verbatim: initial.isEmpty ? "?" : initial)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.teal)
                .frame(width: 34, height: 34)
                .background(.teal.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    @ViewBuilder
    private var itemBody: some View {
        switch item.dataType {
        case 2:
            imageBody
        case 4:
            videoBody
        case 3:
            fileOrMediaActionRow(symbol: "waveform", fallback: "语音消息")
        case 8:
            fileOrMediaActionRow(symbol: "doc.fill", fallback: item.title ?? "文件")
        case 5:
            VStack(alignment: .leading, spacing: 4) {
                Label(item.title ?? "链接", systemImage: "link")
                    .font(.subheadline.weight(.medium))
                if let desc = item.desc, !desc.isEmpty {
                    Text(verbatim: desc).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let raw = item.linkURL, let url = URL(string: raw) {
                    Button(raw) { openLinkURL = url }
                        .font(.caption)
                        .lineLimit(1)
                }
            }
        case 17:
            if let nested = item.nestedItems, !nested.isEmpty {
                NavigationLink {
                    ScrollView {
                        ForwardedItemsListView(
                            items: nested,
                            peer: peer,
                            messageID: messageID,
                            packet: packet,
                            store: store,
                            workspace: workspace
                        )
                        .padding(20)
                    }
                    .navigationTitle(item.title ?? "嵌套聊天记录")
                    .navigationBarTitleDisplayMode(.inline)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(item.title ?? "聊天记录", systemImage: "text.bubble")
                                .font(.subheadline.weight(.medium))
                            Text("查看 \(nested.count) 条嵌套消息")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text(verbatim: item.title ?? item.desc ?? "[聊天记录]").font(.body)
            }
        default:
            let content = item.desc ?? item.title ?? "[不支持的消息类型]"
            RichMessageContentView(source: content, outgoing: false) { url in
                openLinkURL = url
            }
        }
    }

    @ViewBuilder
    private var imageBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let img = fullImage ?? thumbImage {
                Button {
                    showFullImage = true
                    if fullImage == nil && item.hasMedia && !loadingFullImage {
                        Task { await loadFullImage() }
                    }
                } label: {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 210, maxHeight: 210)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            } else if loadingThumb || loadingFullImage || loadingMedia {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载图片…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if item.hasMedia || item.hasThumb {
                Button {
                    showFullImage = true
                    if !loadingFullImage {
                        Task { await loadFullImage() }
                    }
                } label: {
                    Label("点击加载图片", systemImage: "photo")
                        .font(.subheadline)
                }
                .disabled(loadingFullImage || loadingMedia || packet == nil || workspace == nil)
            } else {
                Label(item.title ?? "[图片]", systemImage: "photo").font(.subheadline).foregroundStyle(.secondary)
            }
            if let mediaError {
                Text(verbatim: mediaError).font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var videoBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let img = thumbImage {
                ZStack {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 210, maxHeight: 160)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Image(systemName: "play.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.white)
                        .shadow(radius: 4)
                }
            }
            if item.hasMedia, packet != nil, workspace != nil {
                Button {
                    Task { await downloadMediaFile(extFallback: "mp4", isVideo: true) }
                } label: {
                    Label(loadingMedia ? "正在下载视频…" : "下载并播放视频", systemImage: "play.rectangle")
                        .font(.subheadline)
                }
                .disabled(loadingMedia)
            } else if thumbImage == nil {
                Label(item.title ?? "[视频]", systemImage: "video").font(.subheadline).foregroundStyle(.secondary)
            }
            if let mediaError {
                Text(verbatim: mediaError).font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private func fileOrMediaActionRow(symbol: String, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title ?? fallback).font(.subheadline.weight(.medium))
                    if let size = item.fileSize, size > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let url = downloadedFileURL {
                ShareLink(item: url) {
                    Label("分享 / 保存文件", systemImage: "square.and.arrow.up").font(.caption)
                }
            } else if item.hasMedia, packet != nil, workspace != nil {
                Button {
                    Task { await downloadMediaFile(extFallback: item.fileExt ?? "bin", isVideo: false) }
                } label: {
                    Label(loadingMedia ? "正在下载…" : "下载文件", systemImage: "arrow.down.circle").font(.caption)
                }
                .disabled(loadingMedia)
            }
            if let mediaError {
                Text(verbatim: mediaError).font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    private var thumbCacheKey: String { "\(peer)|\(messageID)|\(item.path)|thumb" }
    private var fullCacheKey: String { "\(peer)|\(messageID)|\(item.path)|full" }

    private func persistentSlot(account: String, variant: String) -> AccountMediaCache.Slot? {
        guard let packet else { return nil }
        return AccountMediaCache.Slot(
            account: account,
            key: MessageKey(threadID: peer, serverOrLocalID: messageID),
            variant: variant,
            packet: packet
        )
    }

    private func loadAvatarIfNeeded() async {
        guard avatarImage == nil, let workspace, let raw = item.senderAvatarURL else { return }
        let url = raw.hasPrefix("http://") ? "https://" + raw.dropFirst(7) : raw
        guard url.hasPrefix("https://") else { return }
        let cacheKey = "avatar|\(url)"
        if let cached = ForwardedMediaCache.shared.image(for: cacheKey) {
            avatarImage = cached
            return
        }
        let diskSlot = AccountMediaCache.Slot(
            account: workspace.account,
            key: MessageKey(threadID: "__forwarded_avatar__", serverOrLocalID: url),
            variant: "forwarded-avatar",
            packet: Data(url.utf8)
        )
        if let diskData = await AccountMediaCache.shared.loadPersistent(diskSlot, format: "jpg", maximum: 4 * 1024 * 1024),
           let diskImg = UIImage(data: diskData) {
            ForwardedMediaCache.shared.store(diskImg, for: cacheKey)
            avatarImage = diskImg
            return
        }
        if let img = try? await workspace.loadForwardedAvatar(url: url) {
            ForwardedMediaCache.shared.store(img, for: cacheKey)
            avatarImage = img
            if let encoded = img.jpegData(compressionQuality: 0.90) ?? img.pngData() {
                await AccountMediaCache.shared.savePersistent(diskSlot, data: encoded, format: "jpg")
            }
        }
    }

    private func loadThumb() async {
        guard let workspace, let packet, !loadingThumb else { return }
        if let cached = ForwardedMediaCache.shared.image(for: thumbCacheKey) {
            thumbImage = cached
            mediaError = nil
            return
        }
        if let cachedFull = ForwardedMediaCache.shared.image(for: fullCacheKey) {
            fullImage = cachedFull
            mediaError = nil
            return
        }
        let diskSlot = persistentSlot(account: workspace.account, variant: "forwarded-thumb-\(item.path)")
        if let diskSlot,
           let diskData = await AccountMediaCache.shared.loadPersistent(diskSlot, format: "img", maximum: 16 * 1024 * 1024),
           let diskImg = UIImage(data: diskData) {
            ForwardedMediaCache.shared.store(diskImg, for: thumbCacheKey)
            thumbImage = diskImg
            mediaError = nil
            return
        }
        loadingThumb = true
        defer { loadingThumb = false }
        let useThumb = item.hasThumb
        let p = peer
        let m = messageID
        let path = item.path
        for attempt in 0..<2 {
            if Task.isCancelled { return }
            if let res = try? await ForwardedMediaGate.shared.run({
                try await workspace.loadForwardedMedia(peer: p, messageID: m, packet: packet, itemPath: path, thumbnail: useThumb)
            }), let img = res.image {
                ForwardedMediaCache.shared.store(img, for: thumbCacheKey)
                thumbImage = img
                mediaError = nil
                if let diskSlot, let encoded = img.jpegData(compressionQuality: 0.90) ?? img.pngData() {
                    await AccountMediaCache.shared.savePersistent(diskSlot, data: encoded, format: "img")
                }
                return
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    private func loadFullImage() async {
        guard let workspace, let packet, !loadingFullImage else { return }
        if let cached = ForwardedMediaCache.shared.image(for: fullCacheKey) {
            fullImage = cached
            mediaError = nil
            return
        }
        let diskSlot = persistentSlot(account: workspace.account, variant: "forwarded-full-\(item.path)")
        if let diskSlot,
           let diskData = await AccountMediaCache.shared.loadPersistent(diskSlot, format: "img", maximum: 24 * 1024 * 1024),
           let diskImg = UIImage(data: diskData) {
            ForwardedMediaCache.shared.store(diskImg, for: fullCacheKey)
            fullImage = diskImg
            mediaError = nil
            return
        }
        loadingFullImage = true
        mediaError = nil
        defer { loadingFullImage = false }
        let useThumb = !item.hasMedia
        let p = peer
        let m = messageID
        let path = item.path
        var lastError: Error?
        for attempt in 0..<3 {
            if Task.isCancelled { return }
            do {
                let res = try await ForwardedMediaGate.shared.run {
                    try await workspace.loadForwardedMedia(peer: p, messageID: m, packet: packet, itemPath: path, thumbnail: useThumb)
                }
                if let img = res.image {
                    ForwardedMediaCache.shared.store(img, for: fullCacheKey)
                    fullImage = img
                    mediaError = nil
                    if let diskSlot, let encoded = img.jpegData(compressionQuality: 0.94) ?? img.pngData() {
                        await AccountMediaCache.shared.savePersistent(diskSlot, data: encoded, format: "img")
                    }
                    return
                } else {
                    mediaError = "图片解码失败"
                    return
                }
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(attempt == 0 ? 600 : 1400))
                }
            }
        }
        if let rpcErr = lastError as? PaymentRPCError, case .serviceError(let reason) = rpcErr {
            mediaError = "图片加载失败 (\(reason))"
        } else {
            mediaError = "图片加载失败"
        }
    }

    private func downloadMediaFile(extFallback: String, isVideo: Bool) async {
        guard let workspace, let packet, !loadingMedia else { return }
        loadingMedia = true
        mediaError = nil
        defer { loadingMedia = false }
        let ext = (item.fileExt?.isEmpty == false ? item.fileExt! : extFallback).replacingOccurrences(of: "/", with: "")
        let diskSlot = persistentSlot(account: workspace.account, variant: "forwarded-file-\(item.path)")
        if let diskSlot,
           let diskData = await AccountMediaCache.shared.loadPersistent(diskSlot, format: ext, maximum: 24 * 1024 * 1024) {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("forwarded-\(UUID().uuidString).\(ext)")
            if (try? diskData.write(to: url, options: .atomic)) != nil {
                downloadedFileURL = url
                if isVideo { showVideoPlayer = true }
                return
            }
        }
        do {
            let res = try await workspace.loadForwardedMedia(peer: peer, messageID: messageID, packet: packet, itemPath: item.path, thumbnail: false)
            guard let bytes = res.data else {
                mediaError = "未获取到媒体内容"
                return
            }
            let resolvedExt = (res.fileExt?.isEmpty == false ? res.fileExt! : extFallback).replacingOccurrences(of: "/", with: "")
            if let diskSlot {
                await AccountMediaCache.shared.savePersistent(diskSlot, data: bytes, format: resolvedExt)
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("forwarded-\(UUID().uuidString).\(resolvedExt)")
            try bytes.write(to: url, options: .atomic)
            downloadedFileURL = url
            if isVideo { showVideoPlayer = true }
        } catch {
            mediaError = "下载失败，请稍后重试"
        }
    }
}

private struct ForwardedLinkTarget: Identifiable, Equatable {
    let url: URL
    var id: String { url.absoluteString }
}
