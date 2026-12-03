import SwiftUI
import UIKit
import AVKit

/// An inert copy of the selected content. Message identity is only a local
/// freshness check; none of it is included in the cloud write.
struct ChatCloudFavoriteCopy {
    enum Content {
        case text(String)
        case link(title: String, address: String)

        var command: CloudFavoriteCommand {
            switch self {
            case .text(let value): .saveText(value)
            case .link(let title, let address): .saveLink(title: title, address: address)
            }
        }

        func matches(_ other: Self) -> Bool {
            switch (self, other) {
            case (.text(let original), .text(let current)):
                original.utf8.elementsEqual(current.utf8)
            case (.link(let originalTitle, let originalAddress), .link(let currentTitle, let currentAddress)):
                originalTitle.utf8.elementsEqual(currentTitle.utf8) &&
                    originalAddress.utf8.elementsEqual(currentAddress.utf8)
            default: false
            }
        }
    }

    let key: MessageKey
    let serviceKey: MessageKey
    let content: Content
    private let timestamp: TimeInterval
    private let outgoing: Bool

    init?(row: ChatMessage, plainText: @autoclosure () -> String?) {
        guard !row.isLocal, TextDelivery.validServerID(row.serviceKey.serverOrLocalID), !row.isSystemNotice,
              row.callHistory == nil, row.applicationMessage == nil, row.quoteServerID == nil,
              row.embeddedQuote == nil, row.localPicture != true, row.originalPhotoSource == nil,
              row.attachedImage == nil, row.attachedVideo == nil, row.attachedFile == nil, row.attachedVoice == nil,
              row.attachedSticker == nil, row.attachedForward == nil, !row.hasStaticCard,
              row.protectedAttachmentBytes == 0 else { return nil }
        if let card = row.attachedLink {
            guard card.kind == .link, let title = card.title, Self.validText(title, max: 256),
                  let raw = card.url, !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
                  let address = LinkCard.webAddress(raw)?.absoluteString else { return nil }
            content = .link(title: title, address: address)
        } else {
            guard let text = plainText(), Self.validText(text, max: 8 * 1024) else { return nil }
            content = .text(text)
        }
        key = row.key
        serviceKey = row.serviceKey
        timestamp = row.timestamp
        outgoing = row.outgoing
    }

    func matches(_ other: Self) -> Bool {
        key == other.key && serviceKey == other.serviceKey && timestamp == other.timestamp &&
            outgoing == other.outgoing && content.matches(other.content)
    }

    private static func validText(_ value: String, max: Int) -> Bool {
        FavoriteContent.validText(value, max: max, empty: false) &&
            !value.unicodeScalars.contains { scalar in
                [0x061c, 0x200e, 0x200f, 0xfffe, 0xffff].contains(scalar.value) ||
                    (0x202a...0x202e).contains(scalar.value) || (0x2066...0x206f).contains(scalar.value)
            }
    }
}

extension NativeWorkspace {
    var displayedFavoritesInbox: DemoStore? {
        guard appInForeground, UIApplication.shared.isProtectedDataAvailable,
              let store = messageInboxForDisplay, store.snapshot.account == account else { return nil }
        return store
    }

    func favoriteContent(for message: ChatMessage, in store: DemoStore) -> FavoriteContent? {
        guard displayedFavoritesInbox === store, !message.isLocal, !message.isSystemNotice,
              message.callHistory == nil, message.applicationMessage == nil, message.attachedSticker == nil,
              message.attachedContact == nil, !store.isRecalled(message.key), !store.isRecalled(message.serviceKey),
              !PrivateThread(account: account, peer: message.threadID).enabled else { return nil }
        let source = FavoriteSource(thread: message.threadID, message: message.id)
        let content: FavoriteContent
        if let card = message.attachedLink {
            if card.kind == .channels {
                content = .init(kind: .channels, title: card.headline, text: card.summary ?? "", source: source)
            } else if let address = card.destination {
                content = .init(kind: .link, title: card.headline, text: address.absoluteString, source: source)
            } else { return nil }
        } else if let file = message.attachedFile {
            content = .init(kind: .file, title: file.name, text: "", source: source)
        } else if message.attachedImage != nil {
            content = .init(kind: .image, title: "", text: "", source: source)
        } else if message.attachedVideo != nil {
            content = .init(kind: .video, title: "", text: "", source: source)
        } else if message.attachedVoice != nil {
            content = .init(kind: .voice, title: "", text: "", source: source)
        } else if let place = message.attachedLocation, place.isValid {
            content = .init(kind: .location, title: place.headline, text: place.address ?? "", source: source)
        } else if let record = message.attachedForward {
            content = .init(kind: .chatRecord, title: record.title ?? "", text: "", source: source)
        } else if let text = store.copyableChatText(message) {
            let address = ChatWebLink.plainAddress(text)?.absoluteString
            content = .init(kind: address == nil ? .text : .link, title: "", text: address ?? text, source: source)
        } else { return nil }
        return content.valid ? content : nil
    }

    func saveLocalFavorite(_ key: MessageKey, in store: DemoStore) throws -> Bool {
        guard displayedFavoritesInbox === store,
              let original = store.localReadMessage(key, thread: key.threadID),
              let content = favoriteContent(for: original, in: store) else { throw FavoritesLibrary.Issue.unavailable }
        return try localFavorites.add(content)
    }

    func cloudFavoriteCopy(for row: ChatMessage, in store: DemoStore) -> ChatCloudFavoriteCopy? {
        guard displayedFavoritesInbox === store, !store.isRecalled(row.key), !store.isRecalled(row.serviceKey),
              !PrivateThread(account: account, peer: row.threadID).enabled else { return nil }
        return ChatCloudFavoriteCopy(row: row, plainText: store.copyableChatText(row))
    }

    func isCurrentCloudFavoriteCopy(_ selection: ChatCloudFavoriteCopy, in store: DemoStore) -> Bool {
        guard displayedFavoritesInbox === store,
              let row = store.localReadMessage(selection.key, thread: selection.key.threadID),
              let current = cloudFavoriteCopy(for: row, in: store) else { return false }
        return selection.matches(current)
    }

    func chatVisualFavoriteSource(_ key: MessageKey, staging: AttachmentStaging, url: URL,
                                  format: CloudFavoriteMixedNote.Format, in store: DemoStore,
                                  cachedOnly: Bool = false) -> ChatVisualFavoriteSource? {
        guard displayedFavoritesInbox === store, phase == .connected, let owner = link, receptionGeneration > 0,
              CloudFavoriteChatVisual.validNativePeer(account), CloudFavoriteChatVisual.validNativePeer(key.threadID),
              account != key.threadID, let messageID = UInt64(key.serverOrLocalID),
              (1...UInt64(Int64.max)).contains(messageID), String(messageID) == key.serverOrLocalID,
              store.isCachedOrdinaryContact(key.threadID), store.canMessageIdentity(key.threadID),
              !PrivateThread(account: account, peer: key.threadID).enabled,
              let row = store.localReadMessage(key, thread: key.threadID, cachedOnly: cachedOnly),
              row.key == key, row.serviceKey == key, !store.isRecalled(key),
              !row.isLocal, !row.isSystemNotice, row.callHistory == nil, row.applicationMessage == nil,
              row.groupSenderID == nil, row.quoteServerID == nil, row.embeddedQuote == nil,
              row.attachedForward == nil, row.attachedLink == nil, row.attachedFile == nil, row.attachedVoice == nil,
              row.attachedSticker == nil, !row.hasStaticCard, row.localPicture != true, row.originalPhotoSource == nil,
              let verified = staging.keepableOriginal, verified.receipt.isValid,
              verified.format == format.rawValue, (1...format.kind.maxBytes).contains(verified.receipt.byteCount),
              staging.ready(at: url, confirmedBytes: verified.receipt.byteCount)
        else { return nil }
        let variant: String
        let packet: Data
        switch format {
        case .jpg, .png:
            guard row.attachedVideo == nil, let image = row.attachedImage, let source = image.protectedPacket else { return nil }
            variant = "picture-source-original"
            packet = source
        case .mp4:
            guard row.attachedImage == nil, let video = row.attachedVideo, let source = video.protectedPacket,
                  video.copies.contains(where: { $0.kind == .original && $0.byteCount == verified.receipt.byteCount })
            else { return nil }
            variant = "video-original"
            packet = source
        }
        guard (1...24 * 1024).contains(packet.count),
              verified.slot == AccountMediaCache.Slot(account: account, key: key, variant: variant, packet: packet)
        else { return nil }
        return .init(account: account, owner: ObjectIdentifier(owner), lease: lease, generation: receptionGeneration,
                     messageID: messageID, thread: key.threadID, direction: row.outgoing ? .outbound : .inbound,
                     format: format, packet: packet, sha256: verified.receipt.sha256, byteCount: verified.receipt.byteCount)
    }
}

struct ChatVisualFavoriteSource: Equatable, Sendable {
    let account: String
    let owner: ObjectIdentifier
    let lease: UUID
    let generation: UInt64
    let messageID: UInt64
    let thread: String
    let direction: CloudFavoriteChatVisual.Direction
    let format: CloudFavoriteMixedNote.Format
    let packet: Data
    let sha256: String
    let byteCount: UInt64
}

@MainActor
struct ChatCloudFavoriteVisualAction: View {
    let workspace: NativeWorkspace
    let inbox: DemoStore
    let key: MessageKey
    let staging: AttachmentStaging
    let url: URL
    let format: CloudFavoriteMixedNote.Format
    let permitted: @MainActor () -> Bool
    @Environment(\.scenePhase) private var scene
    @State private var review: Selection?
    @State private var blocked: LocalizedStringKey?

    private struct Selection: Identifiable {
        let id = UUID()
        let source: ChatVisualFavoriteSource
    }

    private func source(cachedOnly: Bool) -> ChatVisualFavoriteSource? {
        guard scene == .active, permitted() else { return nil }
        return workspace.chatVisualFavoriteSource(key, staging: staging, url: url, format: format,
                                                  in: inbox, cachedOnly: cachedOnly)
    }

    var body: some View {
        Group {
            if source(cachedOnly: true) != nil {
                Button("另存原件到微信云端收藏", systemImage: "bookmark.circle", action: openReview)
                    .buttonStyle(.bordered)
                    .disabled(workspace.cloudFavoritesWriting)
            }
        }
        .sheet(item: $review) { selection in
            if canShow(selection) {
                ChatCloudFavoriteVisualReview(source: selection.source, url: url,
                                              current: { canShow(selection) }) { asset, signal in
                    guard canShow(selection), source(cachedOnly: false) == selection.source else { return .notSubmitted }
                    return try await workspace.writeCloudFavorite(.saveChatVisual(asset), in: inbox, transfer: signal)
                }
            }
        }
        .onChange(of: review.map(canShow) ?? false) { _, allowed in
            if !allowed { review = nil }
        }
        .onDisappear { review = nil; blocked = nil }
        .alert("微信云端收藏", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } })) {
            Button("好", role: .cancel) { blocked = nil }
        } message: {
            if let blocked { Text(blocked) }
        }
    }

    private func canShow(_ selection: Selection) -> Bool {
        review?.id == selection.id && source(cachedOnly: true) == selection.source
    }

    private func openReview() {
        guard !workspace.cloudFavoritesWriting, let source = source(cachedOnly: false) else { return }
        do {
            let cache = try CloudFavoritesCache(account: source.account).load()
            switch cache.chatVisualStatus(source.messageID) {
            case .confirmed: blocked = "这条消息的原件已另存到微信云端收藏，不会重复提交。"; return
            case .pending, .unresolved: blocked = "原件收藏结果待确认。请在官方微信核对，不要重复提交。"; return
            case .available: break
            }
            guard cache.pending == nil else {
                blocked = "请先在「微信收藏」核对上一次操作的结果。"
                return
            }
            review = .init(source: source)
        } catch {
            blocked = "无法核对收藏写入记录，未提交。"
        }
    }
}

@MainActor
private struct ChatCloudFavoriteVisualReview: View {
    let source: ChatVisualFavoriteSource
    let url: URL
    let current: @MainActor () -> Bool
    let submit: @MainActor (CloudFavoriteChatVisual, FileTransferSignal) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var media: CloudFavoriteChatVisual?
    @State private var task: Task<Void, Never>?
    @State private var signal: FileTransferSignal?
    @State private var status: LocalizedStringKey?
    @State private var confirmed = false
    @State private var playback: AVPlayer?
    @State private var localClip: PrivateClip?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("微信账号") { Text(verbatim: source.account) }
                    LabeledContent("原件") {
                        Text(verbatim: source.format.rawValue.uppercased() + " · " +
                             ByteCountFormatter.string(fromByteCount: Int64(source.byteCount), countStyle: .file))
                    }
                    if let playback {
                        VideoPlayer(player: playback).frame(height: 220)
                    } else if let media, let image = UIImage(data: media.thumbnail) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 180)
                            .accessibilityLabel(source.format == .mp4 ? "视频原件封面" : "图片原件预览")
                        if source.format == .mp4 {
                            Button("核对视频原件", systemImage: "play.rectangle") { reviewVideo(media) }
                        }
                    } else if status == nil {
                        ProgressView("正在核对原件，尚未提交…")
                    }
                } footer: {
                    Text("只另存到当前微信账号的云端收藏，不会转发给聊天对象。原件可能包含拍摄地点、时间等信息；不会以缩略图或转码文件替代。")
                }
                if task != nil { ProgressView("正在提交并核对微信收藏…") }
                if let status { Text(status) }
            }
            .navigationTitle("另存原件到微信云端收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(status == nil ? "取消" : "关闭") { dismiss() }.disabled(task != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认另存", action: save)
                        .disabled(!current() || media == nil || task != nil || status != nil || confirmed)
                }
            }
        }
        .task { await prepare() }
        .onDisappear {
            signal?.cancel(); task?.cancel(); stopPlayback()
        }
        .interactiveDismissDisabled(task != nil)
        .privacySensitive()
    }

    private func prepare() async {
        guard current(), !Task.isCancelled, media == nil, status == nil else { return }
        do {
            let prepared = try await MixedNoteUploadStaging.prepareSelectedURL(url, maximumBytes: CloudFavoriteMixedNote.maxMediaBytes)
            guard current(), !Task.isCancelled else { return }
            guard prepared.format == source.format, UInt64(prepared.original.count) == source.byteCount else {
                throw NativeIssue.unavailable
            }
            let source = source
            let worker = Task.detached(priority: .userInitiated) {
                CloudFavoriteChatVisual(account: source.account, thread: source.thread, messageID: source.messageID,
                    direction: source.direction, format: source.format, sourcePacket: source.packet, sourceSHA256: source.sha256,
                    original: prepared.original, thumbnail: prepared.thumbnail)
            }
            let checked = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard current(), !Task.isCancelled else { return }
            guard let checked else { throw NativeIssue.unavailable }
            media = checked
        } catch {
            if current(), !Task.isCancelled { status = "无法核对当前原件，未提交。不会改用缩略图或其他版本。" }
        }
    }

    private func reviewVideo(_ media: CloudFavoriteChatVisual) {
        guard current(), media.format == .mp4, playback == nil, task == nil else { return }
        do {
            let clip = try PrivateClip()
            try clip.write(media.original, maxBytes: Int(CloudFavoriteNoteMedia.Kind.video.maxBytes))
            let player = AVPlayer(playerItem: AVPlayerItem(asset: clip.asset))
            player.allowsExternalPlayback = false
            localClip = clip
            playback = player
        } catch { status = "无法核对这个视频原件，未提交。" }
    }

    private func stopPlayback() {
        playback?.pause(); playback?.replaceCurrentItem(with: nil)
        playback = nil; localClip = nil
    }

    private func save() {
        guard current(), let media, let transfer = try? FileTransferSignal(), task == nil, status == nil, !confirmed else { return }
        stopPlayback()
        signal = transfer
        task = Task {
            defer { task = nil; signal = nil }
            guard current(), !Task.isCancelled else { return }
            do {
                let result = try await submit(media, transfer)
                guard current(), !Task.isCancelled else { return }
                switch result {
                case .accepted:
                    confirmed = true
                    status = "微信已确认保存原件。可在「微信收藏」同步查看。"
                case .rejected: status = "微信拒绝了这次原件收藏。"
                case .notSubmitted: status = "未提交。消息已变化、缺少原件校验信息，或当前连接不允许上传。"
                case .needsReview: status = "原件收藏结果待确认。请在官方微信核对，不要重复提交。"
                }
            } catch CloudFavoritesCache.Issue.chatVisualAlreadyHandled {
                if current(), !Task.isCancelled { status = "这条消息已有收藏操作记录，不会重复提交。" }
            } catch CloudFavoritesCache.Issue.pendingWrite {
                if current(), !Task.isCancelled { status = "未提交：请先在「微信收藏」核对上一次操作。" }
            } catch {
                if current(), !Task.isCancelled { status = "未提交：无法记录这次收藏操作。" }
            }
        }
    }
}

@MainActor
struct ChatCloudFavoriteCopyReview: View {
    let account: String
    let copy: ChatCloudFavoriteCopy
    let permitted: @MainActor () -> Bool
    let submit: @MainActor () async throws -> CloudFavoriteReceipt
    @Environment(\.dismiss) private var dismiss
    @State private var task: Task<Void, Never>?
    @State private var status: LocalizedStringKey?
    @State private var receipt: CloudFavoriteReceipt?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch copy.content {
                    case .text(let value):
                        Text(verbatim: value)
                    case .link(let title, let address):
                        LabeledContent("网页标题") { Text(verbatim: title) }
                        VStack(alignment: .leading, spacing: 5) {
                            Text("网页地址").foregroundStyle(.secondary)
                            Text(verbatim: address).font(.footnote.monospaced())
                        }
                        if address.hasPrefix("http://") {
                            Label("此地址使用未加密的 HTTP。保存不会打开网页。", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text("另存内容")
                } footer: {
                    Text("仅新建一条文字或网页收藏，不保留原消息、发送者、聊天来源或附件。不会访问网页或加载缩略图。")
                }
                Section("保存目标") {
                    LabeledContent("微信账号") { Text(verbatim: account) }
                }
                if task != nil { ProgressView("正在保存并核对微信收藏…") }
                if let status { Text(status) }
                else if let receipt { CloudFavoriteInlineSaveResultView(receipt: receipt) }
            }
            .navigationTitle("另存到微信云端收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(status == nil && receipt == nil ? "取消" : "关闭") { dismiss() }.disabled(task != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认另存", action: save).disabled(task != nil || status != nil || receipt != nil || !permitted())
                }
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .privacySensitive()
    }

    private func save() {
        guard task == nil, status == nil, receipt == nil else { return }
        task = Task {
            defer { task = nil }
            guard !Task.isCancelled, permitted() else {
                if !Task.isCancelled { status = "未提交：消息或当前会话已变化，请重新选择。" }
                return
            }
            do {
                let result = try await submit()
                guard !Task.isCancelled, permitted() else { return }
                receipt = result
            } catch CloudFavoritesCache.Issue.pendingWrite {
                if !Task.isCancelled, permitted() { status = "未提交：上次写入待确认。请先在「微信收藏」核对，不要重复保存。" }
            } catch {
                if !Task.isCancelled, permitted() { status = "未提交：无法保存本次操作状态。" }
            }
        }
    }
}

@MainActor
struct FavoritesPanel: View {
    let workspace: NativeWorkspace
    let inbox: DemoStore
    @Environment(\.scenePhase) private var scene
    @State private var items: [FavoriteItem] = []
    @State private var query = ""
    @State private var kind: FavoriteKind?
    @State private var tag: String?
    @State private var editing = false
    @State private var selection = Set<UUID>()
    @State private var editor: Editor?
    @State private var removeTargets: Set<FavoritesLibrary.Target> = []
    @State private var storageFailed = false
    @State private var actionError = false

    private let columns = [GridItem(.adaptive(minimum: 82), spacing: 8)]

    private enum Editor: Identifiable {
        case new(FavoriteKind)
        case note(FavoriteItem)
        case labels([FavoriteItem])
        case rename(String, [FavoriteItem])

        var id: String {
            switch self {
            case .new(let kind): "new-" + kind.rawValue
            case .note(let item): item.id.uuidString
            case .labels: "labels"
            case .rename(let current, _): "rename-" + current
            }
        }
    }

    private var active: Bool { scene == .active && workspace.displayedFavoritesInbox === inbox }
    private var library: FavoritesLibrary { workspace.localFavorites }
    private var visible: [FavoriteItem] {
        items.filter { item in
            guard let source = item.content.source else { return true }
            return !PrivateThread(account: workspace.account, peer: source.thread).enabled
        }
    }
    private var filtered: [FavoriteItem] { FavoritesLibrary.filtered(visible, kind: kind, tag: tag, query: query) }
    private var tags: [String] { Set(visible.flatMap(\.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    private var selected: [FavoriteItem] { filtered.filter { selection.contains($0.id) } }
    private var deleting: Binding<Bool> {
        Binding(get: { !removeTargets.isEmpty }, set: { if !$0 { removeTargets = [] } })
    }

    var body: some View {
        Group {
            if !active {
                ContentUnavailableView("本机收藏暂不可用", systemImage: "lock")
            } else {
                list
                    .searchable(text: $query, prompt: "搜索内容或标签")
                    .toolbar {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button(editing ? AppLanguage.text("完成") : AppLanguage.text("多选")) {
                                editing.toggle()
                                selection.removeAll()
                            }
                            .disabled(storageFailed || visible.isEmpty)
                            Menu {
                                addButton(.note)
                                addButton(.text)
                                addButton(.link)
                            } label: {
                                Image(systemName: "plus")
                            }
                            .accessibilityLabel("新建收藏")
                            .disabled(storageFailed || editing)
                        }
                    }
            }
        }
        .navigationTitle("收藏")
        .onChange(of: active, initial: true) { _, allowed in
            if allowed { reload() }
            else {
                items = []; query = ""; selection = []; editor = nil
                editing = false; removeTargets = []; actionError = false
            }
        }
        .onChange(of: library.revision) { _, _ in reload() }
        .onChange(of: filtered.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .sheet(item: $editor) { route in
            if active { editSheet(route) }
        }
        .alert("删除本机收藏？", isPresented: deleting) {
            Button("删除", role: .destructive) {
                let targets = removeTargets
                removeTargets = []
                perform { try library.remove(targets) }
            }
            Button("取消", role: .cancel) { removeTargets = [] }
        } message: {
            Text("仅从这台设备删除，不会修改微信收藏，也不会删除原聊天消息。")
        }
        .alert("未能保存收藏改动", isPresented: $actionError) {
            Button("好", role: .cancel) {}
        } message: {
            Text("项目可能已变更，或本机存储暂时不可用。请刷新后再试。")
        }
    }

    private var list: some View {
        List {
            Section {
                if query.isEmpty && !editing {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        ForEach(FavoriteKind.allCases) { entry in
                            Button {
                                kind = kind == entry ? nil : entry
                            } label: {
                                Label(LocalizedStringKey(entry.title), systemImage: entry.symbol)
                                    .font(.caption.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 38)
                            }
                            .buttonStyle(.bordered)
                            .tint(kind == entry ? .teal : .secondary)
                            .accessibilityAddTraits(kind == entry ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 4)
                }
                if !tags.isEmpty || tag != nil {
                    Menu {
                        Button("全部标签") { tag = nil }
                        ForEach(tags, id: \.self) { label in
                            Button(label) { tag = label }
                        }
                        if let tag {
                            Button("重命名此标签") {
                                editor = .rename(tag, visible.filter { $0.tags.contains(tag) })
                            }
                            .disabled(editing)
                        }
                    } label: {
                        Label(tag ?? AppLanguage.text("全部标签"), systemImage: "tag")
                    }
                }
            } header: {
                Text("本机收藏")
            } footer: {
                Text("只保存在这台设备，不与微信同步。媒体、位置、视频号和聊天记录保留原消息入口，不另存附件。")
            }

            if storageFailed {
                ContentUnavailableView("无法读取本机收藏", systemImage: "externaldrive.badge.exclamationmark",
                                       description: Text("不会覆盖原有记录。解锁设备后可下拉重试。"))
            } else if filtered.isEmpty {
                ContentUnavailableView(visible.isEmpty ? "还没有收藏" : "没有匹配的收藏",
                                       systemImage: "bookmark",
                                       description: Text(visible.isEmpty ? "长按聊天消息收藏，或用右上角新建。" : "试试其他关键词、类型或标签。"))
            } else {
                Section {
                    ForEach(filtered) { item in row(item) }
                }
            }
        }
        .refreshable { reload() }
        .safeAreaInset(edge: .bottom) {
            if editing {
                HStack {
                    Button("全选当前结果") { selection = Set(filtered.map(\.id)) }.disabled(filtered.isEmpty)
                    Spacer()
                    Button("加标签") { editor = .labels(selected) }.disabled(selected.isEmpty)
                    Button(role: .destructive) { markForDeletion(selected) } label: {
                        Label("删除", systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .disabled(selected.isEmpty)
                }
                .padding().background(.regularMaterial)
            }
        }
    }

    @ViewBuilder private func row(_ item: FavoriteItem) -> some View {
        if editing {
            Button {
                if !selection.insert(item.id).inserted { selection.remove(item.id) }
            } label: {
                HStack {
                    Image(systemName: selection.contains(item.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(.teal)
                    rowLabel(item)
                }
            }.buttonStyle(.plain)
                .accessibilityAddTraits(selection.contains(item.id) ? .isSelected : [])
        } else {
            NavigationLink {
                detail(item.id)
            } label: {
                rowLabel(item)
            }
            .contextMenu { actions(item) }
            .swipeActions(allowsFullSwipe: false) {
                Button(role: .destructive) { markForDeletion([item]) } label: { Label("删除", systemImage: "trash") }
            }
        }
    }

    private func rowLabel(_ item: FavoriteItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.content.kind.symbol).frame(width: 23).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: item.label).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !item.content.text.isEmpty {
                    Text(verbatim: item.content.text).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 7) {
                    if item.pinned { Image(systemName: "pin.fill").accessibilityLabel("已置顶") }
                    Text(item.created, format: .dateTime.year().month().day())
                    if !item.tags.isEmpty { Text(verbatim: item.tags.joined(separator: " · ")).lineLimit(1) }
                }.font(.caption2).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func detail(_ id: UUID) -> some View {
        if active, !storageFailed, let item = visible.first(where: { $0.id == id }) {
            FavoriteDetail(item: item, workspace: workspace, inbox: inbox) { actions(item) }
        } else {
            ContentUnavailableView("收藏已不可用", systemImage: "bookmark.slash")
        }
    }

    @ViewBuilder private func actions(_ item: FavoriteItem) -> some View {
        if item.content.kind == .note {
            Button { editor = .note(item) } label: { Label("编辑笔记", systemImage: "square.and.pencil") }
        }
        Button { editor = .labels([item]) } label: { Label("编辑标签", systemImage: "tag") }
        Button { perform { try library.togglePinned(.init(item)) } } label: {
            Label(item.pinned ? AppLanguage.text("取消置顶") : AppLanguage.text("置顶"),
                  systemImage: item.pinned ? "pin.slash" : "pin")
        }
        if !item.content.referenceOnly {
            ShareLink(item: [item.content.title, item.content.text].filter { !$0.isEmpty }.joined(separator: "\n")) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
        }
        Button(role: .destructive) { markForDeletion([item]) } label: { Label("删除", systemImage: "trash") }
    }

    private func addButton(_ kind: FavoriteKind) -> some View {
        Button { editor = .new(kind) } label: { Label(LocalizedStringKey(kind.title), systemImage: kind.symbol) }
    }

    private func markForDeletion(_ selected: [FavoriteItem]) {
        removeTargets = Set(selected.map(FavoritesLibrary.Target.init))
    }

    private func editSheet(_ route: Editor) -> some View {
        switch route {
        case .new(let kind):
            return FavoriteEditor(kind: kind, title: "", text: "", tags: false) { title, text in
                try commit { _ = try library.add(.init(kind: kind, title: title, text: text, source: nil)) }
            }
        case .note(let item):
            return FavoriteEditor(kind: .note, title: item.content.title, text: item.content.text, tags: false) { title, text in
                try commit { try library.editNote(.init(item), title: title, text: text) }
            }
        case .labels(let entries):
            let initial = entries.count == 1 ? entries.first?.tags.joined(separator: "，") ?? "" : ""
            return FavoriteEditor(kind: nil, title: "", text: initial, tags: true) { _, text in
                try commit {
                    let fields = text.components(separatedBy: CharacterSet(charactersIn: "，,"))
                    try library.setTags(Set(entries.map(FavoritesLibrary.Target.init)), tags: fields, merging: entries.count > 1)
                }
            }
        case .rename(let label, let entries):
            return FavoriteEditor(kind: nil, title: "", text: label, tags: true, rename: true) { _, text in
                try commit {
                    try library.renameTag(label, to: text, targets: Set(entries.map(FavoritesLibrary.Target.init)))
                    tag = FavoritesLibrary.cleanTags([text])?.first
                }
            }
        }
    }

    private func commit(_ action: () throws -> Void) throws {
        guard active, !storageFailed else { throw FavoritesLibrary.Issue.unavailable }
        try action()
        reload()
    }

    private func perform(_ action: () throws -> Void) {
        do { try commit(action); selection = [] }
        catch { reload(); if active { actionError = true } }
    }

    private func reload() {
        guard active else { return }
        do { items = try library.items(); storageFailed = false }
        catch { items = []; selection = []; editing = false; storageFailed = true }
    }
}

@MainActor
private struct FavoriteDetail<Actions: View>: View {
    let item: FavoriteItem
    let workspace: NativeWorkspace
    let inbox: DemoStore
    @ViewBuilder let actions: () -> Actions
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var linkPreview: ChatWebLink?

    private var source: (Chat, MessageKey)? {
        guard scene == .active, workspace.displayedFavoritesInbox === inbox, let value = item.content.source,
              !PrivateThread(account: workspace.account, peer: value.thread).enabled else { return nil }
        let key = MessageKey(threadID: value.thread, serverOrLocalID: value.message)
        guard let chat = inbox.chats.first(where: { $0.id == value.thread }),
              inbox.localReadMessage(key, thread: value.thread) != nil else { return nil }
        return (chat, key)
    }

    private var canDisplay: Bool {
        guard scene == .active, workspace.displayedFavoritesInbox === inbox else { return false }
        if let origin = item.content.source, PrivateThread(account: workspace.account, peer: origin.thread).enabled {
            return false
        }
        return true
    }

    var body: some View {
        Group {
            if canDisplay { detailList }
            else { ContentUnavailableView("收藏已不可用", systemImage: "bookmark.slash") }
        }
        .onChange(of: canDisplay) { _, value in if !value { linkPreview = nil } }
    }

    private var detailList: some View {
        List {
            Section {
                if !item.content.text.isEmpty {
                    Text(verbatim: item.content.text).textSelection(.enabled)
                }
                if item.content.kind == .link, let url = FavoriteContent.webAddress(item.content.text) {
                    Button {
                        linkPreview = .init(id: .init(threadID: "local-favorites", serverOrLocalID: item.id.uuidString),
                                            source: .plain(item.content.text), address: url)
                    } label: { Label("核对并打开网页", systemImage: "arrow.up.right.square") }
                }
                if item.content.referenceOnly {
                    Label("这条收藏只记录来源，没有另存原始附件。", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let (chat, key) = source {
                    NavigationLink {
                        Conversation(chat: chat, store: inbox, native: workspace, initialSearchTarget: key)
                    } label: { Label("查看原消息", systemImage: "bubble.left") }
                } else if item.content.source != nil {
                    Label("原消息不可用", systemImage: "bubble.left")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text(LocalizedStringKey(item.content.kind.title))
            }
            if !item.tags.isEmpty {
                Section("标签") { Text(verbatim: item.tags.joined(separator: " · ")) }
            }
        }
        .navigationTitle(item.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu { actions() } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("收藏操作")
            }
        }
        .onChange(of: item.id) { _, _ in linkPreview = nil }
        .onChange(of: scene) { _, value in if value != .active { linkPreview = nil } }
        .sheet(item: $linkPreview) { link in
            LinkOpenPanel(link: link) {
                guard canDisplay, let current = try? workspace.localFavorites.items().first(where: { $0.id == item.id }),
                      current.revision == item.revision,
                      FavoriteContent.webAddress(current.content.text) == link.address else { return }
                linkPreview = nil
                openURL(link.address)
            }
        }
    }
}

@MainActor
private struct FavoriteEditor: View {
    let kind: FavoriteKind?
    let tags: Bool
    let rename: Bool
    let save: (String, String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var text: String
    @State private var saveFailed = false

    init(kind: FavoriteKind?, title: String, text: String, tags: Bool, rename: Bool = false,
         save: @escaping (String, String) throws -> Void) {
        self.kind = kind
        self.tags = tags
        self.rename = rename
        self.save = save
        _title = State(initialValue: title)
        _text = State(initialValue: text)
    }

    private func submit() {
        do {
            try save(title, kind == .link || tags ? trimmed : text)
            dismiss()
        } catch {
            saveFailed = true
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var caption: LocalizedStringKey {
        if rename { return "重命名标签" }
        if tags { return "编辑标签" }
        return LocalizedStringKey(kind?.title ?? "收藏")
    }

    var body: some View {
        NavigationStack {
            Form {
                if tags {
                    TextField(rename ? AppLanguage.text("新标签") : AppLanguage.text("标签，用逗号分隔"), text: $text)
                } else {
                    TextField("标题（可选）", text: $title)
                    if kind == .link {
                        TextField("https://", text: $text)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } else {
                        TextEditor(text: $text).frame(minHeight: 160).accessibilityLabel("内容")
                    }
                }
                if saveFailed { Text("内容超限、格式无效或本机保存失败。").foregroundStyle(.red) }
            }
            .navigationTitle(caption)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: submit)
                    .disabled((!tags || rename) && trimmed.isEmpty)
                }
            }
        }
    }
}
