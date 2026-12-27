import ChatCore
import CoreImage
import CoreImage.CIFilterBuiltins
import PencilKit
import SwiftUI
import UIKit
import PhotosUI
import AVKit
import AVFoundation
import ImageIO
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

@Observable
@MainActor
final class TimelineScrollState {
    var isScrolling = false
    var nearLatest = true
    @ObservationIgnored var firstVisibleMessage: MessageKey?
    @ObservationIgnored var edge = ConversationTimelineEdge()

    func recordEdge(_ sample: ConversationTimelineEdge.Sample) {
        edge.record(sample)
        let next = edge.nearLatest
        if nearLatest != next { nearLatest = next }
    }

    func holdForJump() {
        edge.holdForJump()
        let next = edge.nearLatest
        if nearLatest != next { nearLatest = next }
    }

    func finishedJump() {
        edge.finishedJump()
        let next = edge.nearLatest
        if nearLatest != next { nearLatest = next }
    }
}

// MARK: - 快捷回复模板

@MainActor
@Observable
final class QuickReplyStore {
    static let shared = QuickReplyStore()

    static let defaultReplies: [String] = [
        "收到，谢谢",
        "好的，马上处理",
        "稍后回复你",
        "在忙，晚点联系",
        "辛苦了",
        "没问题",
    ]

    var items: [String] = []

    @ObservationIgnored private let defaultsKey = "xiaomei.quickReplies.v1"

    private init() {
        if UserDefaults.standard.object(forKey: defaultsKey) == nil {
            items = Self.defaultReplies
        } else {
            let saved = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
            items = saved.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    func add(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !items.contains(trimmed) {
            items.append(trimmed)
            persist()
        }
    }

    func update(at index: Int, to text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard items.indices.contains(index), !trimmed.isEmpty else { return }
        items[index] = trimmed
        persist()
    }

    func remove(atOffsets offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        persist()
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func resetDefaults() {
        items = Self.defaultReplies
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(items, forKey: defaultsKey)
    }
}

@MainActor
struct QuickReplyPickerSheet: View {
    var onInsert: (String) -> Void
    var onSendNow: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var store = QuickReplyStore.shared
    @State private var newPhrase = ""
    @State private var showManager = false

    var body: some View {
        NavigationStack {
            List {
                Section(AppLanguage.text("快速新增")) {
                    HStack(spacing: 8) {
                        TextField(AppLanguage.text("输入常用短语…"), text: $newPhrase)
                        Button(AppLanguage.text("添加")) {
                            store.add(newPhrase)
                            newPhrase = ""
                        }
                        .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section {
                    if store.items.isEmpty {
                        ContentUnavailableView(
                            AppLanguage.text("暂无快捷回复"),
                            systemImage: "text.bubble",
                            description: Text(AppLanguage.text("可在上方新增常用短语，或点击右上角「管理」恢复默认模板。"))
                        )
                    } else {
                        ForEach(Array(store.items.enumerated()), id: \.offset) { _, phrase in
                            HStack(spacing: 10) {
                                Button {
                                    onInsert(phrase)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(phrase)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                        Text(AppLanguage.text("轻点填入输入框"))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if let onSendNow {
                                    Button(AppLanguage.text("发送")) {
                                        onSendNow(phrase)
                                        dismiss()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .onDelete { store.remove(atOffsets: $0) }
                        .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                    }
                } header: {
                    Text(AppLanguage.text("常用回复模板"))
                }
            }
            .navigationTitle(AppLanguage.text("快捷回复"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(AppLanguage.text("管理")) { showManager = true }
                }
            }
            .sheet(isPresented: $showManager) {
                QuickReplyManagerSheet()
            }
        }
    }
}

@MainActor
struct QuickReplyManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = QuickReplyStore.shared
    @State private var newPhrase = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            List {
                Section(AppLanguage.text("添加短语")) {
                    HStack(spacing: 8) {
                        TextField(AppLanguage.text("输入新的快捷回复…"), text: $newPhrase)
                        Button(AppLanguage.text("添加")) {
                            store.add(newPhrase)
                            newPhrase = ""
                        }
                        .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section {
                    if store.items.isEmpty {
                        Text(AppLanguage.text("暂无短语，可添加或恢复默认模板。"))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(store.items.enumerated()), id: \.offset) { index, phrase in
                            HStack {
                                Text(phrase)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    editingIndex = index
                                    editingText = phrase
                                } label: {
                                    Image(systemName: "pencil")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .onDelete { store.remove(atOffsets: $0) }
                        .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                    }
                } header: {
                    Text(AppLanguage.text("短语列表（支持拖动排序与左滑删除）"))
                }

                Section {
                    Button(role: .destructive) {
                        confirmReset = true
                    } label: {
                        Label(AppLanguage.text("恢复默认短语"), systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .navigationTitle(AppLanguage.text("快捷回复短语库"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("完成")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
            }
            .alert(AppLanguage.text("编辑快捷回复"), isPresented: Binding(
                get: { editingIndex != nil },
                set: { if !$0 { editingIndex = nil } }
            )) {
                TextField(AppLanguage.text("短语内容"), text: $editingText)
                Button(AppLanguage.text("保存")) {
                    if let idx = editingIndex {
                        store.update(at: idx, to: editingText)
                    }
                    editingIndex = nil
                }
                Button(AppLanguage.text("取消"), role: .cancel) { editingIndex = nil }
            }
            .alert(AppLanguage.text("恢复默认短语？"), isPresented: $confirmReset) {
                Button(AppLanguage.text("恢复默认"), role: .destructive) {
                    store.resetDefaults()
                }
                Button(AppLanguage.text("取消"), role: .cancel) {}
            } message: {
                Text(AppLanguage.text("将重置为内置常用短语列表，当前自定义修改会被覆盖。"))
            }
        }
    }
}

// MARK: - 关怀模式点击消息朗读

@MainActor
@Observable
final class CareModeSpeechController: NSObject, AVSpeechSynthesizerDelegate {
    var speakingKey: MessageKey?

    @ObservationIgnored private var _synthesizer: AVSpeechSynthesizer?

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let existing = _synthesizer {
            return existing
        }
        let created = AVSpeechSynthesizer()
        created.delegate = self
        _synthesizer = created
        return created
    }

    func toggleSpeak(_ text: String, key: MessageKey) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if speakingKey == key && _synthesizer?.isSpeaking == true {
            stop()
            return
        }
        stop()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)

        let utterance = AVSpeechUtterance(string: trimmed)
        let hasCJK = trimmed.range(of: "\\p{Han}", options: .regularExpression) != nil
        utterance.voice = AVSpeechSynthesisVoice(language: hasCJK ? "zh-CN" : Locale.current.identifier)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        speakingKey = key
        ensureSynthesizer().speak(utterance)
    }

    func stop() {
        if let syn = _synthesizer, syn.isSpeaking || syn.isPaused {
            syn.stopSpeaking(at: .immediate)
        }
        speakingKey = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.speakingKey = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.speakingKey = nil
        }
    }
}

private struct ReturnToLatestOverlay: View {
    let scrollState: TimelineScrollState
    let initialized: Bool
    let readingSearchTarget: Bool
    let historyNewer: Bool
    let jumping: Bool
    let hasLatest: Bool
    var newMessageCount: Int = 0
    let action: () -> Void

    var body: some View {
        if initialized && !readingSearchTarget && (historyNewer || !scrollState.nearLatest),
           !jumping, hasLatest {
            Button(action: action) {
                Label(
                    newMessageCount > 0
                        ? AppLanguage.text("\(newMessageCount) 条新消息")
                        : AppLanguage.text("回到最新"),
                    systemImage: "arrow.down"
                )
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .foregroundStyle(newMessageCount > 0 ? .white : .teal)
                .background(newMessageCount > 0 ? AnyShapeStyle(Color.teal) : AnyShapeStyle(.regularMaterial), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 14)
            .padding(.bottom, 6)
        }
    }
}

@MainActor
/// Lazy construction is not visibility: measure the scroll viewport and
/// require a brief stay on-screen so a fast fling cannot queue old media.
private struct VisibleHistoryMedia: ViewModifier {
    let row: ChatMessage
    let store: DemoStore
    let workspace: NativeWorkspace?
    let baseEnabled: Bool
    let scrollState: TimelineScrollState

    @State private var reader = UUID()
    @State private var visible = false

    @ViewBuilder func body(content: Content) -> some View {
        if let workspace, AutomaticMediaItem.supportsVisibleHistory(row) || row.attachedImage?.protectedPacket != nil {
            let hasCachedImage = row.attachedImage != nil
                && workspace.hasPreferredConversationPicture(row.key, in: store, cachedOnly: true)
            let hasCachedPoster = row.attachedVideo != nil
                && workspace.cachedVideoPoster(row.key, in: store, cachedOnly: true) != nil
            let policy = workspace.mediaPolicy
            let networkReady = policy.visiblePolicy.allows(workspace.mediaNetwork, foreground: workspace.appInForeground)
            let needsLoad = !(hasCachedImage || hasCachedPoster)
            let requested = needsLoad && visible && baseEnabled && !scrollState.isScrolling && workspace.phase == .connected && workspace.appInForeground ? row : nil
            content
                .mediaRowVisibility { showing in
                    visible = showing
                    if !showing { workspace.withdrawVisibleHistoryMedia(reader: reader, in: store) }
                }
                .task(id: Demand(row: requested, policy: policy, networkReady: networkReady)) {
                    guard !Task.isCancelled else { return }
                    workspace.withdrawVisibleHistoryMedia(reader: reader, in: store)
                    guard let requested else { return }
                    await workspace.restoreVisibleCachedMedia(requested.key, in: store)
                    guard !Task.isCancelled else { return }
                    let restoredImage = requested.attachedImage != nil
                        && workspace.hasPreferredConversationPicture(requested.key, in: store, cachedOnly: true)
                    let restoredPoster = requested.attachedVideo != nil
                        && workspace.cachedVideoPoster(requested.key, in: store, cachedOnly: true) != nil
                    if restoredImage || restoredPoster { return }
                    guard networkReady else { return }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard !Task.isCancelled else { return }
                    workspace.prefetchVisibleHistoryMedia(requested.key, reader: reader, in: store)
                }
                .onChange(of: workspace.automaticMediaWaiting < MediaDownloadPolicy.maxQueued) { _, hasRoom in
                    // A row that remained visible while the queue was full
                    // doesn't receive another geometry event.
                    if hasRoom, networkReady, let requested {
                        workspace.prefetchVisibleHistoryMedia(requested.key, reader: reader, in: store)
                    }
                }
                .onDisappear { workspace.withdrawVisibleHistoryMedia(reader: reader, in: store) }
        } else {
            content
        }
    }

    private struct Demand: Equatable {
        let row: ChatMessage?
        let policy: MediaDownloadPolicy
        let networkReady: Bool
    }
}

fileprivate enum TimelineDisplayItem: Identifiable, Equatable {
    case single(index: Int, message: ChatMessage, showDateHeader: Bool)
    case imageGroup(firstIndex: Int, groupID: String, messages: [ChatMessage], showDateHeader: Bool)
    case imageGroupCollapse(groupID: String, count: Int, outgoing: Bool)

    var id: String {
        switch self {
        case .single(_, let message, _):
            if message.attachedFile?.uploading == true || message.uploadPosition != nil {
                return "upload-" + (message.uploadPosition?.id ?? message.id) + ":" + (message.uploadSender ?? "")
            }
            return "s-" + message.key.serverOrLocalID
        case .imageGroup(_, let groupID, _, _): return "g-" + groupID
        case .imageGroupCollapse(let groupID, _, _): return "gc-" + groupID
        }
    }

    var primaryKey: MessageKey? {
        switch self {
        case .single(_, let message, _): return message.key
        case .imageGroup(_, _, let messages, _): return messages.first?.key
        case .imageGroupCollapse: return nil
        }
    }
}

fileprivate struct TimelineJump: Identifiable, Equatable {
    enum Placement: Equatable { case top, center, latest }
    let id = UUID()
    let key: MessageKey
    let placement: Placement
    let animated: Bool
}

private final class TimelineHostingCell: UITableViewCell {
    static let reuseIdentifier = "TimelineHostingCell"
    let visibility = TimelineRowVisibility()
    var boundRowID: ConversationTimelineTableView.RowID?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        visibility.isVisible = false
        boundRowID = nil
    }
}

private final class ConversationTableView: UITableView {
    var onCheckPinnedToBottom: (() -> Bool)?
    private var lastBoundsHeight: CGFloat = 0
    private var lastBottomInset: CGFloat = 0
    private var lastContentHeight: CGFloat = 0

    override func layoutSubviews() {
        // Sample the old bottom before UIKit sizes newly decoded media. A
        // later scroll delegate callback may already see the enlarged content.
        let shouldPin = !isDragging && !isTracking && !isDecelerating && (onCheckPinnedToBottom?() ?? false)
        let previousContentHeight = lastContentHeight
        let prevHeight = lastBoundsHeight
        let prevBottomInset = lastBottomInset
        super.layoutSubviews()
        let curHeight = bounds.height
        let curBottomInset = adjustedContentInset.bottom
        lastBoundsHeight = curHeight
        lastBottomInset = curBottomInset
        let viewportShrank = (prevHeight > 0 && curHeight < prevHeight - 0.5) || (curBottomInset > prevBottomInset + 0.5)
        lastContentHeight = contentSize.height
        let reflow = previousContentHeight > 0 && contentSize.height > previousContentHeight + 0.5
        if shouldPin && (viewportShrank || reflow) {
            let maxY = max(-adjustedContentInset.top, contentSize.height + adjustedContentInset.bottom - bounds.height)
            if contentOffset.y < maxY - 1 {
                setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            }
        }
    }
}

private struct ConversationTimelineTableView: UIViewRepresentable {
    enum Section: Hashable { case header, messages, footer }

    enum RowID: Hashable {
        case accountBanner
        case historyStatus
        case loadOlder
        case item(String)
        case loadNewer
    }

    enum HistoryStatusKind: Equatable {
        case failed
        case loading
        case emptyFileTransfer
        case emptyIndexed
    }

    let chat: Chat
    let store: DemoStore
    let native: NativeWorkspace?
    let scrollState: TimelineScrollState
    let accountLabel: String
    let historyStatus: HistoryStatusKind?
    let showLoadOlder: Bool
    let showLoadNewer: Bool
    let items: [TimelineDisplayItem]
    let latestKey: MessageKey?
    let firstHistoryKey: MessageKey?
    let timelineInitialized: Bool
    let readingSearchTarget: Bool
    let searchAnchor: MessageKey?
    let alignedSearchTarget: MessageKey?
    let highlightedOrigin: String?
    let patWiggleKey: MessageKey?
    let savingImageGroupID: String?
    let canView: Bool
    let canSend: Bool
    let sceneActive: Bool
    let isReadingForNotification: Bool
    let multiSelecting: Bool
    let multiSelectedKeys: Set<MessageKey>
    let textTranslations: [MessageKey: MessageTranslationStore.EntryState]
    let voiceTranscripts: [MessageKey: MessageTranslationStore.EntryState]
    let timelineJump: TimelineJump?
    let onRetryHistoryRead: () -> Void
    let onLoadOlder: () -> Void
    let onLoadNewer: () -> Void
    let onReachedTop: () -> Void
    let onScrollChanged: (Bool) -> Void
    let onAlignedSearchTarget: (MessageKey) -> Void
    let onFinishedJump: (UUID) -> Void
    let onCollapseImageGroup: (String) -> Void
    let renderSingle: (ChatMessage, MessageKey?) -> AnyView
    let renderImageGroup: (String, [ChatMessage], MessageKey?) -> AnyView

    @Environment(\.timeZone) private var timeZone
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> ConversationTableView {
        let tableView = ConversationTableView(frame: .zero, style: .plain)
        tableView.separatorStyle = .none
        tableView.allowsSelection = false
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = .interactive
        tableView.contentInsetAdjustmentBehavior = .automatic
        tableView.selfSizingInvalidation = .enabledIncludingConstraints
        tableView.sectionHeaderTopPadding = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.contentInset = UIEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        tableView.register(TimelineHostingCell.self, forCellReuseIdentifier: TimelineHostingCell.reuseIdentifier)
        tableView.delegate = context.coordinator

        let coordinator = context.coordinator
        tableView.onCheckPinnedToBottom = { [weak coordinator] in
            coordinator?.isNearLatest ?? false
        }

        let dataSource = UITableViewDiffableDataSource<Section, RowID>(tableView: tableView) { [weak coordinator] table, indexPath, rowID in
            let cell = table.dequeueReusableCell(withIdentifier: TimelineHostingCell.reuseIdentifier, for: indexPath) as! TimelineHostingCell
            cell.boundRowID = rowID
            coordinator?.configure(cell: cell, rowID: rowID)
            return cell
        }
        dataSource.defaultRowAnimation = .none
        coordinator.dataSource = dataSource
        coordinator.tableView = tableView
        coordinator.applyUpdate(self, to: tableView)
        return tableView
    }

    func updateUIView(_ tableView: ConversationTableView, context: Context) {
        context.coordinator.applyUpdate(self, to: tableView)
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDelegate {
        private enum RowFingerprint: Equatable {
            case accountBanner(String)
            case historyStatus(HistoryStatusKind)
            case loadOlder
            case loadNewer
            case single(
                item: TimelineDisplayItem,
                canView: Bool,
                canSend: Bool,
                sceneActive: Bool,
                readingNotif: Bool,
                highlighted: Bool,
                patWiggling: Bool,
                recalled: Bool,
                recallPhase: RecallPhase?,
                deliveryPhase: DeliveryPhase?,
                senderName: String?,
                multiSelecting: Bool,
                multiSelected: Bool,
                textTranslation: MessageTranslationStore.EntryState?,
                voiceTranscript: MessageTranslationStore.EntryState?
            )
            case imageGroup(
                item: TimelineDisplayItem,
                canView: Bool,
                canSend: Bool,
                sceneActive: Bool,
                readingNotif: Bool,
                highlighted: Bool,
                saving: Bool,
                senderName: String?
            )
            case imageGroupCollapse(TimelineDisplayItem)
        }

        var parent: ConversationTimelineTableView
        weak var tableView: ConversationTableView?
        var dataSource: UITableViewDiffableDataSource<Section, RowID>?

        private var timeZone: TimeZone
        private var openURL: OpenURLAction
        private var reduceMotion: Bool
        private var itemsByID: [String: TimelineDisplayItem] = [:]
        private var fingerprints: [RowID: RowFingerprint] = [:]
        private var orderedMessageIDs: [String] = []
        private var heightCache: [RowID: CGFloat] = [:]
        private var didInitialScroll = false
        private var lastHandledJumpID: UUID?
        private var isApplyingProgrammaticScroll = false
        private var lastChatID: String

        var isNearLatest: Bool {
            parent.sceneActive && !parent.readingSearchTarget && !parent.showLoadNewer &&
                !parent.scrollState.isScrolling && !isApplyingProgrammaticScroll &&
                parent.timelineJump == nil && parent.scrollState.edge.nearLatest
        }

        init(_ parent: ConversationTimelineTableView) {
            self.parent = parent
            self.timeZone = parent.timeZone
            self.openURL = parent.openURL
            self.reduceMotion = parent.reduceMotion
            self.lastChatID = parent.chat.id
        }

        func applyUpdate(_ newParent: ConversationTimelineTableView, to tableView: ConversationTableView) {
            self.parent = newParent
            self.timeZone = newParent.timeZone
            self.openURL = newParent.openURL
            self.reduceMotion = newParent.reduceMotion

            if lastChatID != newParent.chat.id {
                lastChatID = newParent.chat.id
                didInitialScroll = false
                lastHandledJumpID = nil
                heightCache.removeAll()
            }

            guard let dataSource else { return }

            var newItemsByID: [String: TimelineDisplayItem] = [:]
            newItemsByID.reserveCapacity(newParent.items.count)
            var newMessageIDs: [String] = []
            newMessageIDs.reserveCapacity(newParent.items.count)
            var newFingerprints: [RowID: RowFingerprint] = [:]
            newFingerprints.reserveCapacity(newParent.items.count + 4)

            var snapshot = NSDiffableDataSourceSnapshot<Section, RowID>()
            snapshot.appendSections([.header, .messages, .footer])

            var headerIDs: [RowID] = [.accountBanner]
            newFingerprints[.accountBanner] = .accountBanner(newParent.accountLabel)
            if let status = newParent.historyStatus {
                headerIDs.append(.historyStatus)
                newFingerprints[.historyStatus] = .historyStatus(status)
            }
            if newParent.showLoadOlder {
                headerIDs.append(.loadOlder)
                newFingerprints[.loadOlder] = .loadOlder
            }
            snapshot.appendItems(headerIDs, toSection: .header)

            var messageRowIDs: [RowID] = []
            messageRowIDs.reserveCapacity(newParent.items.count)
            for item in newParent.items {
                let itemID = item.id
                let rowID = RowID.item(itemID)
                newItemsByID[itemID] = item
                newMessageIDs.append(itemID)
                messageRowIDs.append(rowID)
                newFingerprints[rowID] = makeFingerprint(for: item, parent: newParent)
            }
            snapshot.appendItems(messageRowIDs, toSection: .messages)

            if newParent.showLoadNewer {
                snapshot.appendItems([.loadNewer], toSection: .footer)
                newFingerprints[.loadNewer] = .loadNewer
            }

            let oldSnapshot = dataSource.snapshot()
            let oldAllIDs = oldSnapshot.itemIdentifiers
            let newAllIDs = snapshot.itemIdentifiers
            let changedIDs = newAllIDs.filter { rowID in
                guard let oldFP = fingerprints[rowID], let newFP = newFingerprints[rowID] else { return false }
                return oldFP != newFP
            }

            itemsByID = newItemsByID

            if oldAllIDs == newAllIDs {
                fingerprints = newFingerprints
                if !changedIDs.isEmpty {
                    for id in changedIDs { heightCache.removeValue(forKey: id) }
                    snapshot.reconfigureItems(changedIDs)
                    dataSource.apply(snapshot, animatingDifferences: false)
                }
            } else {
                // Detect prepend of older messages to preserve exact pixel scroll offset.
                let isPrepend: Bool = {
                    guard newParent.timelineJump == nil,
                          !newParent.scrollState.edge.nearLatest,
                          let oldFirst = orderedMessageIDs.first,
                          let newIdx = newMessageIDs.firstIndex(of: oldFirst),
                          newIdx > 0 else { return false }
                    return true
                }()

                var anchorRowID: RowID?
                var anchorDelta: CGFloat = 0
                if isPrepend, let visiblePaths = tableView.indexPathsForVisibleRows {
                    for path in visiblePaths {
                        if let id = dataSource.itemIdentifier(for: path), case .item = id {
                            anchorRowID = id
                            anchorDelta = tableView.rectForRow(at: path).minY - tableView.contentOffset.y
                            break
                        }
                    }
                }

                let existingSet = Set(oldAllIDs)
                let reconfigureTargets = changedIDs.filter { existingSet.contains($0) }
                if !reconfigureTargets.isEmpty {
                    for id in reconfigureTargets { heightCache.removeValue(forKey: id) }
                    snapshot.reconfigureItems(reconfigureTargets)
                }

                fingerprints = newFingerprints
                orderedMessageIDs = newMessageIDs

                if let anchorRowID {
                    UIView.performWithoutAnimation {
                        dataSource.apply(snapshot, animatingDifferences: false)
                        tableView.layoutIfNeeded()
                        if let newPath = dataSource.indexPath(for: anchorRowID) {
                            let newMinY = tableView.rectForRow(at: newPath).minY
                            let minOffset = -tableView.adjustedContentInset.top
                            let maxOffset = max(minOffset, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
                            let targetY = min(maxOffset, max(minOffset, newMinY - anchorDelta))
                            isApplyingProgrammaticScroll = true
                            tableView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
                            isApplyingProgrammaticScroll = false
                        }
                    }
                } else {
                    dataSource.apply(snapshot, animatingDifferences: false)
                }
            }
            orderedMessageIDs = newMessageIDs

            if !didInitialScroll && !newParent.readingSearchTarget && newParent.timelineJump == nil && !newParent.items.isEmpty {
                didInitialScroll = true
                tableView.layoutIfNeeded()
                scrollToBottom(tableView, animated: false)
                DispatchQueue.main.async { [weak self, weak tableView] in
                    guard let self, let tableView, !tableView.isDragging, !tableView.isTracking,
                          !tableView.isDecelerating, self.parent.timelineJump == nil, !self.parent.readingSearchTarget else { return }
                    self.scrollToBottom(tableView, animated: false)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak tableView] in
                    guard let self, let tableView, !tableView.isDragging, !tableView.isTracking,
                          !tableView.isDecelerating, self.parent.timelineJump == nil, !self.parent.readingSearchTarget else { return }
                    self.scrollToBottom(tableView, animated: false)
                }
            }

            if let jump = newParent.timelineJump, jump.id != lastHandledJumpID {
                lastHandledJumpID = jump.id
                didInitialScroll = true
                let animated = jump.animated && !reduceMotion
                switch jump.placement {
                case .latest:
                    if !newParent.items.isEmpty {
                        scrollToBottom(tableView, animated: animated)
                    }
                case .top, .center:
                    if let targetRowID = resolveRowID(for: jump.key),
                       let indexPath = dataSource.indexPath(for: targetRowID) {
                        let position: UITableView.ScrollPosition = jump.placement == .top ? .top : .middle
                        isApplyingProgrammaticScroll = true
                        tableView.scrollToRow(at: indexPath, at: position, animated: animated)
                        isApplyingProgrammaticScroll = false
                    }
                }
                let finishedID = jump.id
                Task { @MainActor [weak self] in
                    self?.parent.onFinishedJump(finishedID)
                }
            }
        }

        private func makeFingerprint(for item: TimelineDisplayItem, parent: ConversationTimelineTableView) -> RowFingerprint {
            switch item {
            case .single(_, let message, _):
                let highlighted = parent.searchAnchor == message.key || parent.highlightedOrigin == message.id
                return .single(
                    item: item,
                    canView: parent.canView,
                    canSend: parent.canSend,
                    sceneActive: parent.sceneActive,
                    readingNotif: parent.isReadingForNotification,
                    highlighted: highlighted,
                    patWiggling: parent.patWiggleKey == message.key,
                    recalled: parent.store.isRecalled(message.serviceKey),
                    recallPhase: parent.store.displayRecall(message.serviceKey),
                    deliveryPhase: parent.store.displayPhase(message),
                    senderName: parent.store.verifiedSender(message)?.displayName,
                    multiSelecting: parent.multiSelecting,
                    multiSelected: parent.multiSelecting && parent.multiSelectedKeys.contains(message.key),
                    textTranslation: parent.textTranslations[message.key],
                    voiceTranscript: parent.voiceTranscripts[message.key]
                )
            case .imageGroup(_, let groupID, let groupMessages, _):
                let first = groupMessages[0]
                let highlighted = (parent.searchAnchor.map { anchor in groupMessages.contains(where: { $0.key == anchor }) } ?? false) ||
                    (parent.highlightedOrigin.map { origin in groupMessages.contains(where: { $0.id == origin }) } ?? false)
                return .imageGroup(
                    item: item,
                    canView: parent.canView,
                    canSend: parent.canSend,
                    sceneActive: parent.sceneActive,
                    readingNotif: parent.isReadingForNotification,
                    highlighted: highlighted,
                    saving: parent.savingImageGroupID == groupID,
                    senderName: parent.store.verifiedSender(first)?.displayName
                )
            case .imageGroupCollapse:
                return .imageGroupCollapse(item)
            }
        }

        private func resolveRowID(for key: MessageKey) -> RowID? {
            let singleID = "s-" + key.serverOrLocalID
            if itemsByID[singleID] != nil { return .item(singleID) }
            for (itemID, item) in itemsByID {
                if item.primaryKey == key { return .item(itemID) }
                if case .imageGroup(_, _, let groupMessages, _) = item,
                   groupMessages.contains(where: { $0.key == key }) {
                    return .item(itemID)
                }
            }
            return nil
        }

        private func scrollToBottom(_ tableView: UITableView, animated: Bool) {
            guard let dataSource else { return }
            let sections = dataSource.numberOfSections(in: tableView)
            for section in stride(from: sections - 1, through: 0, by: -1) {
                let count = dataSource.tableView(tableView, numberOfRowsInSection: section)
                if count > 0 {
                    isApplyingProgrammaticScroll = true
                    tableView.scrollToRow(at: IndexPath(row: count - 1, section: section), at: .bottom, animated: animated)
                    if !animated {
                        tableView.layoutIfNeeded()
                        let minOffset = -tableView.adjustedContentInset.top
                        let maxOffset = max(minOffset, tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
                        tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: maxOffset), animated: false)
                    }
                    isApplyingProgrammaticScroll = false
                    return
                }
            }
        }

        func configure(cell: TimelineHostingCell, rowID: RowID) {
            let view: AnyView
            switch rowID {
            case .accountBanner:
                view = AnyView(
                    Label(parent.accountLabel, systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                )
            case .historyStatus:
                switch parent.historyStatus {
                case .failed:
                    view = AnyView(
                        Button("重试读取本机历史", action: parent.onRetryHistoryRead)
                            .frame(minHeight: 44)
                            .frame(maxWidth: .infinity)
                    )
                case .loading:
                    view = AnyView(
                        ProgressView("正在读取本机聊天记录…")
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity)
                    )
                case .emptyFileTransfer:
                    view = AnyView(
                        ContentUnavailableView(
                            AppLanguage.text("在设备之间传文件"),
                            systemImage: parent.chat.symbol,
                            description: Text(AppLanguage.text("发送给当前微信账号的文件传输助手。用回形针选取文件，发送前可以核对。"))
                        )
                    )
                case .emptyIndexed:
                    view = AnyView(
                        ContentUnavailableView("暂无本机消息", systemImage: "bubble.left")
                    )
                case nil:
                    view = AnyView(EmptyView())
                }
            case .loadOlder:
                view = AnyView(
                    Button(action: parent.onLoadOlder) {
                        Label(AppLanguage.text("查看更早的本机消息"), systemImage: "clock.arrow.circlepath")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .frame(maxWidth: .infinity)
                )
            case .loadNewer:
                view = AnyView(
                    Button("查看较新的本机消息", action: parent.onLoadNewer)
                        .frame(maxWidth: .infinity)
                )
            case .item(let itemID):
                guard let item = itemsByID[itemID] else {
                    cell.contentConfiguration = nil
                    return
                }
                view = makeItemView(item, rowID: rowID)
            }

            cell.contentConfiguration = UIHostingConfiguration {
                view
                    .id(rowID)
                    .environment(\.timelineRowVisibility, cell.visibility)
                    .environment(\.timeZone, timeZone)
                    .environment(\.openURL, openURL)
            }
            .margins(.horizontal, 16)
            .margins(.vertical, 6)
            .background(.clear)
        }

        private func makeItemView(_ item: TimelineDisplayItem, rowID: RowID) -> AnyView {
            let store = parent.store
            let native = parent.native
            let scrollState = parent.scrollState
            let onCollapseImageGroup = parent.onCollapseImageGroup
            let mediaEnabled = parent.canView && parent.isReadingForNotification && parent.sceneActive
            switch item {
            case .single(_, let message, let showDateHeader):
                let needsMediaWatch = native != nil &&
                    (AutomaticMediaItem.supportsVisibleHistory(message) || message.attachedImage?.protectedPacket != nil)
                let bodyContent = VStack(spacing: 12) {
                    if showDateHeader {
                        Text(verbatim: ConversationTimestamp.formatDayHeader(message.date, in: timeZone))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.secondary.opacity(0.10), in: Capsule())
                    }
                    parent.renderSingle(message, parent.searchAnchor)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(message.isSystemNotice ? AppLanguage.text("系统提示") : (message.outgoing ? "我" : parent.chat.title))
                }
                if needsMediaWatch {
                    return AnyView(
                        bodyContent
                            .modifier(VisibleHistoryMedia(row: message, store: store, workspace: native,
                                                          baseEnabled: mediaEnabled, scrollState: scrollState))
                    )
                } else {
                    return AnyView(bodyContent)
                }
            case .imageGroup(_, let groupID, let groupMessages, let showDateHeader):
                let first = groupMessages[0]
                return AnyView(
                    VStack(spacing: 12) {
                        if showDateHeader {
                            Text(verbatim: ConversationTimestamp.formatDayHeader(first.date, in: timeZone))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.secondary.opacity(0.10), in: Capsule())
                        }
                        parent.renderImageGroup(groupID, groupMessages, parent.searchAnchor)
                            .background {
                                ForEach(Array(groupMessages.prefix(3)), id: \.key) { member in
                                    Color.clear
                                        .frame(width: 1, height: 1)
                                        .modifier(VisibleHistoryMedia(row: member, store: store, workspace: native,
                                                                      baseEnabled: mediaEnabled,
                                                                      scrollState: scrollState))
                                }
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(first.outgoing ? "我发送的图片组" : "\(parent.chat.title)发送的图片组")
                    }
                )
            case .imageGroupCollapse(let groupID, let count, let outgoing):
                return AnyView(
                    HStack {
                        if outgoing { Spacer(minLength: 24) }
                        Button {
                            onCollapseImageGroup(groupID)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.up")
                                    .font(.caption2.weight(.semibold))
                                Text("收起 \(count)")
                                    .monospacedDigit()
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(.secondarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        if !outgoing { Spacer(minLength: 24) }
                    }
                )
            }
        }

        func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
            guard let rowID = dataSource?.itemIdentifier(for: indexPath) else { return 64 }
            if let cached = heightCache[rowID] { return cached }
            switch rowID {
            case .accountBanner, .loadOlder, .loadNewer: return 44
            case .historyStatus: return parent.historyStatus == .loading ? 90 : 180
            case .item(let itemID):
                guard let item = itemsByID[itemID] else { return 64 }
                switch item {
                case .imageGroup(_, _, _, let showHeader): return showHeader ? 290 : 256
                case .imageGroupCollapse: return 44
                case .single(_, let msg, let showHeader):
                    let header: CGFloat = showHeader ? 34 : 0
                    if msg.attachedImage != nil || msg.attachedVideo != nil { return header + 230 }
                    if msg.attachedSticker != nil { return header + 140 }
                    if msg.attachedLink != nil || msg.attachedForward != nil || msg.attachedContact != nil ||
                        msg.attachedLocation != nil || msg.attachedFile != nil || msg.dueReminder != nil { return header + 135 }
                    if msg.isSystemNotice { return header + 38 }
                    return header + max(64, min(260, 46 + CGFloat(msg.body.count / 18) * 20))
                }
            }
        }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            UITableView.automaticDimension
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard let hostingCell = cell as? TimelineHostingCell else { return }
            hostingCell.visibility.isVisible = true
            if let rowID = hostingCell.boundRowID {
                let h = cell.frame.height
                if h > 1 { recordHeight(h, for: rowID) }
                if case .item(let itemID) = rowID,
                   let anchor = parent.searchAnchor,
                   parent.alignedSearchTarget != anchor,
                   let item = itemsByID[itemID],
                   item.primaryKey == anchor {
                    parent.onAlignedSearchTarget(anchor)
                    Task { @MainActor [weak self, weak tableView] in
                        await Task.yield()
                        guard let self, let tableView, let path = self.dataSource?.indexPath(for: rowID) else { return }
                        self.isApplyingProgrammaticScroll = true
                        tableView.scrollToRow(at: path, at: .middle, animated: false)
                        self.isApplyingProgrammaticScroll = false
                    }
                }
            }
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard let hostingCell = cell as? TimelineHostingCell else { return }
            hostingCell.visibility.isVisible = false
            if let rowID = hostingCell.boundRowID {
                let h = cell.frame.height
                if h > 1 { recordHeight(h, for: rowID) }
            }
        }

        private func recordHeight(_ height: CGFloat, for rowID: RowID) {
            if heightCache.count >= 2000 { heightCache.removeAll(keepingCapacity: true) }
            heightCache[rowID] = height
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            parent.onScrollChanged(true)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                finishScrolling(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishScrolling(scrollView)
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            syncScrollMetrics(scrollView)
        }

        private func finishScrolling(_ scrollView: UIScrollView) {
            syncScrollMetrics(scrollView)
            parent.onScrollChanged(false)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isApplyingProgrammaticScroll else { return }
            syncScrollMetrics(scrollView)
        }

        private func syncScrollMetrics(_ scrollView: UIScrollView) {
            guard scrollView.bounds.height > 0 else { return }
            let inset = scrollView.adjustedContentInset
            let maxOffsetY = max(-inset.top, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
            let nearLatest = scrollView.contentOffset.y >= maxOffsetY - 52
            parent.scrollState.recordEdge(.init(latest: parent.latestKey, near: nearLatest))

            guard let tableView = scrollView as? UITableView,
                  let visiblePaths = tableView.indexPathsForVisibleRows else { return }
            var firstVisibleKey: MessageKey?
            for path in visiblePaths {
                if let rowID = dataSource?.itemIdentifier(for: path),
                   case .item(let itemID) = rowID,
                   let key = itemsByID[itemID]?.primaryKey {
                    firstVisibleKey = key
                    break
                }
            }
            if parent.scrollState.firstVisibleMessage != firstVisibleKey {
                parent.scrollState.firstVisibleMessage = firstVisibleKey
                if let key = firstVisibleKey, key == parent.firstHistoryKey,
                   parent.timelineInitialized && !parent.scrollState.edge.nearLatest {
                    parent.onReachedTop()
                }
            }
        }

    }
}

@Observable
@MainActor
private final class ComposerDraftState {
    var text = ""
    var conflict = false
    var notSaved = false
    @ObservationIgnored var revision: UUID?
}

private struct AutomaticMediaActivitySection: View {
    let key: MessageKey
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.scenePhase) private var scene
    @State private var reader = UUID()
    @State private var retryUnavailable = false

    var body: some View {
        let rows = workspace.automaticMediaActivity.rows(for: key).filter {
            if $0.id.isPicturePreview || $0.id.kind == .moviePoster { return false }
            return true
        }
        Group {
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    AutomaticMediaStatusRow(status: row)
                    if row.id.isPicturePreview, row.phase == .unavailable {
                        Button("重试") {
                            guard scene == .active else { return }
                            retryUnavailable = !workspace.retryPicturePreview(key, reader: reader, in: store)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.semibold))
                        .accessibilityLabel("重试下载图片预览")
                    }
                }
                .frame(maxWidth: 240, alignment: .leading)
            }
        }
        .onDisappear { workspace.withdrawVisibleHistoryMedia(reader: reader, in: store) }
        .alert("暂时无法重试", isPresented: $retryUnavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请检查网络和自动下载设置，或轻点图片手动获取。")
        }
    }
}

private struct InlinePictureBubbleSlot: View {
    let key: MessageKey
    let attached: AttachedPicture
    let store: DemoStore
    let workspace: NativeWorkspace?
    let scrollState: TimelineScrollState
    let onOpen: () -> Void
    @Environment(\.scenePhase) private var scene
    @State private var reader = UUID()

    var body: some View {
        let reserved = ConversationMediaTileSize.fitting(
            width: attached.thumbWidth ?? 0,
            height: attached.thumbHeight ?? 0
        )
        let activity = workspace?.automaticMediaActivity.rows(for: key).first { $0.id.isPicturePreview }
        let isLoading = activity.map {
            switch $0.phase {
            case .fetching, .receiving, .verifying: return true
            case .unavailable, .connectionLimit: return false
            }
        } ?? false
        let progress: Double? = activity.flatMap {
            if case .receiving(let bytes, let total) = $0.phase, total > 0 {
                return min(1, Double(bytes) / Double(total))
            }
            return nil
        }
        let failed = activity?.phase == .unavailable

        Button(action: onOpen) {
            if let picture = workspace?.cachedConversationPicture(key, in: store, cachedOnly: true) {
                InlineConversationPicture(picture: picture, scrollState: scrollState)
            } else {
                InlineMediaPlaceholder(
                    title: "图片",
                    symbol: "photo",
                    size: reserved,
                    isLoading: isLoading,
                    progress: progress,
                    failed: failed,
                    onRetry: failed ? {
                        guard scene == .active else { return }
                        _ = workspace?.retryPicturePreview(key, reader: reader, in: store)
                    } : nil
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看图片")
        .onDisappear { workspace?.withdrawVisibleHistoryMedia(reader: reader, in: store) }
    }
}

private struct InlineVideoBubbleSlot: View {
    let key: MessageKey
    let video: AttachedVideo
    let store: DemoStore
    let workspace: NativeWorkspace?
    let onOpen: () -> Void

    var body: some View {
        let reserved = ConversationMediaTileSize.fitting(
            width: video.thumbWidth ?? 0,
            height: video.thumbHeight ?? 0
        )
        let activity = workspace?.automaticMediaActivity.rows(for: key).first {
            if case .movie = $0.id.kind { return true }
            return $0.id.kind == .moviePoster
        }
        let isLoading = activity.map {
            switch $0.phase {
            case .fetching, .receiving, .verifying: return true
            case .unavailable, .connectionLimit: return false
            }
        } ?? false
        let progress: Double? = activity.flatMap {
            if case .receiving(let bytes, let total) = $0.phase, total > 0 {
                return min(1, Double(bytes) / Double(total))
            }
            return nil
        }
        let hasCachedCopy = video.copies.contains { workspace?.cachedVideo(key, kind: $0.kind) != nil }
        Button(action: onOpen) {
            VideoCard(
                video: video,
                note: AppLanguage.text("轻点播放"),
                enabled: true,
                poster: workspace?.cachedVideoPoster(key, in: store, cachedOnly: true),
                reservedSize: reserved,
                isLoading: isLoading,
                progress: progress,
                cached: hasCachedCopy
            )
        }
        .buttonStyle(.plain)
    }
}

private struct InlineFileBubbleSlot: View {
    let key: MessageKey
    let file: AttachedFile
    let workspace: NativeWorkspace?
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            let ready = workspace?.cachedFile(key, cachedOnly: true) != nil
            AttachmentCard(file: file, status: ready ? AppLanguage.text("已下载") : AppLanguage.text("查看文件"),
                           action: ready ? "checkmark.circle" : "arrow.down.circle")
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开文件详情")
    }
}

private struct InlineVoiceBubbleSlot: View {
    let key: MessageKey
    let voice: AttachedVoice
    let workspace: NativeWorkspace?
    let onPlay: () -> Void

    var body: some View {
        Button(action: onPlay) {
            VoiceCard(voice: voice, note: workspace?.hasCachedVoice(key, cachedOnly: true) == true
                      ? AppLanguage.text("已下载 · 轻点播放") : AppLanguage.text("轻点播放"))
        }
        .buttonStyle(.plain)
        .disabled(workspace?.voiceDisplay != nil)
    }
}

private struct ConversationComposerInputSection: View {
    let chat: Chat
    let store: DemoStore
    let native: NativeWorkspace?
    let canSend: Bool
    let scenePhase: ScenePhase
    let isReadingForNotification: Bool
    let restoredComposerDraft: Bool
    let importing: Bool
    let openingPhoto: Bool
    let importingVideo: Bool
    let importingFile: Bool
    let hasAttachmentSendTask: Bool
    let hasVoiceSendTask: Bool
    let typeSize: DynamicTypeSize
    let quoting: MessageKey?
    let quotingPartialText: String?
    let mentioning: [String]
    let mentioningEveryone: Bool
    @Bindable var composerDraft: ComposerDraftState
    @Binding var selectedPhotos: [PhotosPickerItem]
    @Binding var chooseMembers: Bool
    @Binding var chooseSticker: Bool
    @Binding var recordingVoice: Bool
    @Binding var confirmReloadComposer: Bool
    @Binding var showQuickReplies: Bool
    var composerFocused: FocusState<Bool>.Binding
    let permitsCombinedText: (ConversationComposerDraft) -> Bool
    let importProviders: ([NSItemProvider]) -> Bool
    let sendAttachmentsFromComposer: (ConversationAttachmentDraft, ConversationComposerDraft?) -> Void
    let prepareTextSend: (ConversationComposerDraft) -> Void
    let saveComposerDraft: () -> Void

    @State private var dictation = VoiceDictationController()
    @State private var dictationPrefix = ""

    private var currentInput: ConversationComposerDraft {
        .init(text: composerDraft.text, quote: quoting, mentions: mentioning,
              mentionEveryone: mentioningEveryone, quotePartialText: quotingPartialText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if composerDraft.conflict {
                HStack {
                    Text(AppLanguage.text("此会话的本机草稿已在别处更新。"))
                    Spacer(minLength: 4)
                    Button(AppLanguage.text("重新载入")) { confirmReloadComposer = true }
                        .frame(minHeight: 44)
                }
                .font(.footnote)
            } else if composerDraft.notSaved {
                Label(AppLanguage.text("草稿未能保存；关闭前可复制当前文字。"), systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if dictation.isRecording || dictation.errorMessage != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if dictation.isRecording {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform.circle.fill")
                                .foregroundStyle(.red)
                            Text(AppLanguage.text("正在语音转文字"))
                                .font(.caption.weight(.semibold))
                            Button {
                                let nextLocale = dictation.selectedLocaleIdentifier == "zh-CN" ? "en-US" : "zh-CN"
                                startOrSwitchDictation(locale: nextLocale)
                            } label: {
                                Text(dictation.selectedLocaleIdentifier == "zh-CN" ? "中文" : "EN")
                                    .font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            Spacer()
                            Button(AppLanguage.text("停止")) {
                                dictation.stopDictation()
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            if !composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               canSend, permitsCombinedText(currentInput) {
                                Button(AppLanguage.text("发送")) {
                                    dictation.stopDictation()
                                    prepareTextSend(currentInput)
                                }
                                .font(.caption)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                        }
                    }
                    if let err = dictation.errorMessage {
                        HStack(spacing: 6) {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                            Spacer()
                            Button {
                                dictation.errorMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            MessageComposerLayout(prefersStacked: typeSize.isAccessibilitySize) {
                HStack(spacing: 4) {
                    PhotosPicker(selection: $selectedPhotos, maxSelectionCount: ReviewedPictureBatch.limit,
                                 selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current) {
                        Group {
                            if importing { ProgressView() }
                            else { Image(systemName: "photo").font(.title3.weight(.semibold)) }
                        }
                        .frame(minWidth: 38, minHeight: 44)
                    }
                    .disabled(openingPhoto || !canSend || store.attachmentBatchProgress != nil || hasAttachmentSendTask)
                    .accessibilityLabel(AppLanguage.text("chat.composer.photos", defaultValue: "从相册选图，最多 \(ReviewedPictureBatch.limit) 张"))
                    PasteButton(supportedContentTypes: ProviderAttachmentBatch.contentTypes) { providers in
                        _ = importProviders(providers)
                    }.labelStyle(.iconOnly).buttonBorderShape(.capsule)
                        .accessibilityLabel("粘贴图片、视频或文件到草稿")
                        .disabled(!canSend || importing || hasAttachmentSendTask)
                    Button {
                        composerFocused.wrappedValue = false
                        showQuickReplies = true
                    } label: {
                        Image(systemName: "text.bubble")
                            .font(.title3.weight(.semibold))
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .accessibilityLabel(AppLanguage.text("快捷回复"))
                    .disabled(!canSend)
                    if chat.id.hasSuffix("@chatroom") {
                        Button { chooseMembers = true } label: {
                            Image(systemName: "at").font(.title3.weight(.semibold))
                                .frame(minWidth: 34, minHeight: 44)
                        }
                        .accessibilityLabel(AppLanguage.text("提及群成员"))
                        .disabled(!canSend)
                    }
                }
                TextField(native == nil ? AppLanguage.text("输入演示消息") : AppLanguage.text("输入消息"),
                          text: $composerDraft.text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(typeSize.isAccessibilitySize ? 2...3 : 1...4)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .focused(composerFocused)
                    .disabled(!restoredComposerDraft)
                HStack(spacing: 4) {
                    Button {
                        toggleDictation()
                    } label: {
                        Image(systemName: dictation.isRecording ? "stop.circle.fill" : "mic")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(dictation.isRecording ? Color.red : Color.accentColor)
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .accessibilityLabel(dictation.isRecording ? AppLanguage.text("停止语音听写") : AppLanguage.text("语音实时输入"))
                    .disabled(!canSend || !restoredComposerDraft)
                    Button {
                        composerFocused.wrappedValue = false
                        chooseSticker = true
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.title3.weight(.semibold))
                            .frame(minWidth: 32, minHeight: 44)
                    }
                    .accessibilityLabel(AppLanguage.text("表情"))
                    .disabled(!canSend)
                    composerAction
                }
            }
        }
        .task(id: currentInput) {
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            guard !Task.isCancelled, scenePhase == .active, canSend, isReadingForNotification else { return }
            saveComposerDraft()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { dictation.stopDictation() }
        }
        .onDisappear { dictation.stopDictation() }
    }

    private func toggleDictation() {
        if dictation.isRecording {
            dictation.stopDictation()
        } else {
            startOrSwitchDictation(locale: dictation.selectedLocaleIdentifier)
        }
    }

    private func startOrSwitchDictation(locale: String) {
        composerFocused.wrappedValue = false
        let current = composerDraft.text
        let separator = (current.isEmpty || current.hasSuffix("\n") || current.hasSuffix(" ")) ? "" : " "
        dictationPrefix = current + separator
        let prefix = dictationPrefix
        Task {
            await dictation.startDictation(localeIdentifier: locale) { partial in
                composerDraft.text = prefix + partial
            }
        }
    }

    @ViewBuilder private var composerAction: some View {
        let attachments = store.attachmentDraft(in: chat.id)
        let text = composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : currentInput
        if attachments == nil, text == nil {
            Button {
                composerFocused.wrappedValue = false
                recordingVoice = true
            } label: {
                Image(systemName: "mic.circle.fill")
                    .font(.system(size: 32))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(AppLanguage.text("录制或导入语音消息"))
            .disabled(!canSend || native?.voiceDisplay != nil || hasVoiceSendTask || store.voiceSendProgress != nil)
        } else {
            Button {
                guard store.attachmentDraft(in: chat.id)?.id == attachments?.id else { return }
                if let attachments {
                    sendAttachmentsFromComposer(attachments, text)
                } else if let text {
                    prepareTextSend(text)
                }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 32))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(attachments?.containsOriginalMedia == true ? AppLanguage.text("核对附件") :
                                (native == nil ? AppLanguage.text("提交本机演示消息") : AppLanguage.text("发送消息")))
            .disabled(!canSend || (text.map { !permitsCombinedText($0) } ?? false) ||
                      (attachments != nil && (hasAttachmentSendTask || store.attachmentBatchProgress != nil ||
                                              openingPhoto || importingVideo || importingFile)))
        }
    }
}

struct Conversation: View {
    let chat: Chat
    let store: DemoStore
    var native: NativeWorkspace? = nil
    var initialSearchTarget: MessageKey? = nil

    private struct Route: Hashable {
        let store: ObjectIdentifier
        let thread: String
        let searchTarget: MessageKey?
    }

    var body: some View {
        if let native, !chat.group {
            let thread = PrivateThread(account: native.account, peer: chat.id)
            PrivateModeRoute(thread: thread) {
                PrivateConversation(chat: chat, store: store, workspace: native, thread: thread) {
                    thread.setEnabled(false)
                }
            } ordinary: {
                normal
            }.id(thread.token)
        } else { normal }
    }

    private var normal: some View {
        ConversationScreen(chat: chat, store: store, native: native, initialSearchTarget: initialSearchTarget)
            .id(Route(store: ObjectIdentifier(store), thread: chat.id, searchTarget: initialSearchTarget))
    }
}

private struct PrivateModeRoute<Private: View, Ordinary: View>: View {
    let thread: PrivateThread
    @AppStorage private var privateMode: Bool
    @ViewBuilder let hidden: () -> Private
    @ViewBuilder let ordinary: () -> Ordinary

    init(thread: PrivateThread, @ViewBuilder hidden: @escaping () -> Private,
         @ViewBuilder ordinary: @escaping () -> Ordinary) {
        self.thread = thread
        self.hidden = hidden
        self.ordinary = ordinary
        _privateMode = AppStorage(wrappedValue: false, thread.modeKey)
    }

    var body: some View {
        if privateMode || thread.destroyCutoff != nil { hidden() }
        else { ordinary() }
    }
}

private struct DueReminderDestination: Hashable {
    let chat: Chat
    let target: MessageKey
}

private struct ConversationScreen: View {
    @Environment(\.timeZone) private var timeZone
    let chat: Chat
    let store: DemoStore
    var native: NativeWorkspace? = nil
    var initialSearchTarget: MessageKey? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var composerDraft = ComposerDraftState()
    @State private var restoredComposerDraft = false
    @State private var typingController: TypingIndicatorController?
    @State private var confirmReloadComposer = false
    @State private var confirmReadSync = false
    @State private var readBoundary: ConversationReadBoundary?
    @State private var readFeedback: String?
    @State private var showReadFeedback = false
    @State private var syncingRead = false
    private struct AutomaticRead: Equatable {
        let operation: String
        let boundary: ConversationReadBoundary
        let lease: UUID
    }
    @State private var attemptedRead: AutomaticRead?
    @State private var invalid = false
    @State private var confirmEveryoneSend = false
    @State private var queuedCancellationError: String?
    @State private var confirmRecall = false
    @State private var pendingRecall: RecallPrompt?
    @State private var recallNotice = false
    @State private var favoriteNotice: String?
    @State private var cloudFavoriteSelection: CloudFavoriteSelection?
    @State private var unavailableCloudFavorite = false
    @State private var pending: PendingSend?
    @State private var highlightedOrigin: String?
    @State private var dismissedSearchTarget = false
    @State private var alignedSearchTarget: MessageKey?
    @State private var timeline = ConversationTimeline()
    @State private var timelineJump: TimelineJump?
    @State private var notificationReader = UUID()
    @State private var isReadingForNotification = false
    @State private var quoting: MessageKey?
    @State private var quotingPartialText: String?
    @State private var partialQuoteSheetMessage: ChatMessage?
    @State private var mentioning: [String] = []
    @State private var mentioningEveryone = false
    @State private var chooseMembers = false
    @State private var showGroupVoicePicker = false
    @State private var galleryEntry: ConversationMediaEntry?
    @State private var galleryOrigin: MessageKey?
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @State private var chooseOriginalPhoto = false
    @State private var selectedOriginalPhotos: [PhotosPickerItem] = []
    @State private var attachmentReview: ConversationAttachmentDraft?
    @State private var reviewedComposerText: ConversationComposerDraft?
    @State private var attachmentSendTask: Task<Void, Never>?
    @State private var bizProfile: BizProfilePayload?
    @State private var bizShowKeyboard = false
    @State private var bizOpenURL: URL?
    @State private var showWeRunFromBiz = false
    @State private var showMyWeRunHome = false
    @State private var bizActionNotice: String?

    private var isOfficialAccountChat: Bool {
        chat.id.hasPrefix("gh_")
    }

    private var resolvedConversationTitle: String {
        let base = store.currentTitle(chat)
        if isOfficialAccountChat, base == chat.id,
           let nick = bizProfile?.nickname?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nick.isEmpty {
            return nick
        }
        return base
    }

    private var effectiveBizMenus: [BizMenuButtonPayload] {
        if let menus = bizProfile?.menuButtons, !menus.isEmpty {
            return menus
        }
        if chat.id == "gh_43f2581f6fd6" {
            return [
                BizMenuButtonPayload(
                    id: 1,
                    buttonType: 2,
                    name: AppLanguage.text("步数排行榜"),
                    key: "werun_rank",
                    value: "werun://rank",
                    actType: 0,
                    nativeUrl: nil,
                    subButtons: []
                ),
            ]
        }
        return []
    }
    @State private var attachmentError: String?
    @State private var photoImportID: UUID?
    @State private var openingPhoto = false
    @State private var pictureError: String?
    @State private var chooseSticker = false
    @State private var shareLink = false
    @State private var shareMusic = false
    @State private var inspectingMusicTarget: InspectingMusicTarget?
    @State private var prefillMusicCard: LinkCard?
    @State private var linkToOpen: ChatWebLink?
    @State private var opensArticleReader = false
    @State private var miniProgramToOpen: MiniProgramLaunchInfo?
    @State private var tingCategoryToOpen: TingCardPayload?
    @StateObject private var cardTingPlayer = TingAudioPlayerController()
    @State private var forwardedSelection: ForwardedSelection?
    @State private var plainForwardSelection: PlainForwardSelection?
    @State private var avatarProfile: Chat?
    @State private var linkNotice: String?
    @State private var stickerPreview: StickerSelection?
    @State private var quoteMediaPreview: QuotedMediaSelection?
    @State private var stickerError = false
    @State private var recordingVoice = false
    @State private var playingVoice: VoiceSelection?
    @State private var sentMediaPreview: SentMediaReference?
    @State private var voiceStatus: String?
    @State private var voiceSendTask: Task<Void, Never>?
    @State private var chooseVideo = false
    @State private var pickVideoOriginal = false
    @State private var selectedVideos: [PhotosPickerItem] = []
    @State private var videoImportRequest: UUID?
    @State private var importingVideo = false
    @State private var videoError: String?
    @State private var chooseFile = false
    @State private var showAttachmentPaste = false
    @State private var attachmentDropTarget = false
    @State private var fileImportMode: ConversationFileImport.Mode = .automatic
    @State private var filePreview: FileSelection?
    @State private var riskFileConfirmTarget: MessageKey?
    @State private var dueReminderDestination: DueReminderDestination?
    @State private var importingFile = false
    @State private var fileRequest = UUID()
    @State private var fileTask: Task<Void, Never>?
    @State private var fileError: String?
    @State private var expandedImageGroupIDs: Set<String> = []
    @State private var probedMediaGroupKeys: Set<MessageKey> = []
    @State private var savingImageGroupID: String?
    @State private var imageGroupSaveNotice: String?
    @State private var patWiggleKey: MessageKey?
    @State private var lastPatAtByTarget: [String: Date] = [:]
    @State private var sendingContactCard = false
    @State private var chooseContactCard = false
    @State private var pendingContactCardTarget: Chat?
    @State private var confirmSendContactCard = false
    @State private var cardFriendTarget: CardFriendSelection?
    @State private var paymentSelection: PaymentSelection?
    @State private var groupNoteEditorTarget: GroupNoteEditorTarget?
    @State private var batchExportTarget: BatchExportTarget?
    @State private var noteExportTarget: CloudNoteTarget?
    @State private var multiSelecting = false
    @State private var multiSelectedKeys: Set<MessageKey> = []
    @State private var entryUnreadCount = 0
    @State private var entryJumpTarget: (key: MessageKey, label: String)?
    @State private var translationStore = MessageTranslationStore()
    @State private var showLocationPicker = false
    @State private var showLiveLocation = false
    @State private var ocrTargetImage: OCRImageTarget?
    @State private var pinnedTopNotice: String?
    @State private var pinnedTopMessages: [ChatRoomTopMsgItem] = []
    @State private var showPinnedSheet = false
    @State private var showMultiSearch = false
    @State private var remindTargetMessage: ChatMessage?
    @State private var remindNotice: String?
    @State private var showQuickReplies = false
    @State private var scheduleTargetMessage: ChatMessage?
    @AppStorage("xiaomei.caremode.taptospeak.v1") private var careModeTapToSpeak = false
    @State private var careModeSpeech = CareModeSpeechController()

    private struct OCRImageTarget: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private struct ConversationMobileFeatureSheets: ViewModifier {
        let chatID: String
        let store: DemoStore
        let native: NativeWorkspace?
        @Binding var showLocationPicker: Bool
        @Binding var showLiveLocation: Bool
        @Binding var ocrTargetImage: OCRImageTarget?
        @Binding var pinnedTopNotice: String?
        @Binding var locationNotice: String?

        func body(content: Content) -> some View {
            content
                .sheet(isPresented: $showLocationPicker) {
                    LocationPickerSheet(recipient: chatID, workspace: native) { _, poi in
                        locationNotice = AppLanguage.text("已发送位置：\(poi.name) · \(poi.address)")
                    }
                }
                .sheet(isPresented: $showLiveLocation) {
                    LiveLocationSessionSheet(chatID: chatID, workspace: native, store: store)
                }
                .sheet(item: $ocrTargetImage) { target in
                    ImageOCRTranslateSheet(image: target.image, workspace: native)
                }
                .alert(AppLanguage.text("群置顶"), isPresented: Binding(
                    get: { pinnedTopNotice != nil },
                    set: { if !$0 { pinnedTopNotice = nil } }
                )) {
                    Button(AppLanguage.text("好"), role: .cancel) { pinnedTopNotice = nil }
                } message: {
                    Text(pinnedTopNotice ?? "")
                }
        }
    }
    private func reloadPinnedTopMessages() async {
        guard chat.group, let native else {
            pinnedTopMessages = []
            return
        }
        let roomID = chat.id
        if case .success(let reply) = await native.callMobileFeature(
            "chatroom_top_msg_detail",
            params: ["room": roomID, "top_ids": [Int]()]
        ), roomID == chat.id {
            pinnedTopMessages = reply.topMessages ?? []
        }
    }

    private func pinnedSenderName(_ item: ChatRoomTopMsgItem) -> String {
        let id = item.sender
        if id.isEmpty { return AppLanguage.text("群成员") }
        if id == native?.account { return AppLanguage.text("我") }
        if let member = store.roster(for: chat.id)?.members.first(where: { $0.id == id }),
           !member.displayName.isEmpty {
            return member.displayName
        }
        return id.hasPrefix("wxid_") ? AppLanguage.text("群成员") : id
    }

    @State private var unreadWhileScrolledUp = 0
    @FocusState private var composerFocused: Bool

    private struct BatchExportTarget: Identifiable {
        let id = UUID()
        let initialSelected: MessageKey?
        var preselectedKeys: Set<MessageKey> = []
    }

    private struct BatchExportSheetModifier: ViewModifier {
        @Binding var target: BatchExportTarget?
        let chatTitle: String
        let messages: [ChatMessage]
        let store: DemoStore
        let workspace: NativeWorkspace?

        func body(content: Content) -> some View {
            content.sheet(item: $target) { item in
                let scopedMessages = item.preselectedKeys.count > 1
                    ? messages.filter { item.preselectedKeys.contains($0.key) }
                    : messages
                let initialKey = item.preselectedKeys.count > 1
                    ? nil
                    : (item.initialSelected ?? item.preselectedKeys.first)
                BatchExportPanel(
                    chatTitle: chatTitle,
                    messages: scopedMessages,
                    initialSelected: initialKey,
                    store: store,
                    workspace: workspace
                )
            }
        }
    }

    private struct GroupNoteEditorTarget: Identifiable {
        let id = UUID()
        let existingNote: GroupNotePayload?
    }

    private struct GroupNoteSheetModifier: ViewModifier {
        @Binding var target: GroupNoteEditorTarget?
        let chatID: String
        let store: DemoStore
        let native: NativeWorkspace?

        func body(content: Content) -> some View {
            content.sheet(item: $target) { item in
                if let native {
                    GroupNoteEditorSheet(
                        chatID: chatID,
                        existingNote: item.existingNote,
                        store: store,
                        native: native,
                        onSubmitted: {
                            Task { await native.refresh() }
                        }
                    )
                }
            }
        }
    }

    private struct CardFriendSelection: Identifiable {
        let id = UUID()
        let card: SharedContactCard
        let peer: String
        let messageID: String
        let packet: Data
    }

    private enum TimelineMarker: Hashable { case latest }


    private struct RecallPrompt {
        let visibleKey: MessageKey
        let target: RecallTarget
    }


    private enum PendingSend {
        case compose(String, MessageKey?, [String], everyone: Bool)
        case queued(MessageKey)
    }

    private func mentionsEveryone(_ intent: PendingSend) -> Bool {
        switch intent {
        case .compose(_, _, _, let everyone): return everyone
        case .queued(let key): return store.queuedMentionsEveryone(key)
        }
    }
    private func submitReadSync(_ boundary: ConversationReadBoundary) {
        guard !syncingRead, scenePhase == .active, canSend, let native, boundary.thread == chat.id else { return }
        syncingRead = true
        Task { @MainActor in
            defer { syncingRead = false }
            guard canSend, scenePhase == .active else { return }
            guard let lease = native.foregroundInboxScope(store: store) else { return }
            let status = await store.syncConversationRead(boundary, confirmedThread: chat.id, permitted: {
                canSend && isReadingForNotification && scenePhase == .active &&
                    native.foregroundInboxScope(store: store) == lease
            }, using: native)
            guard canView, scenePhase == .active else { return }
            readFeedback = status.message
            showReadFeedback = true
        }
    }

    private var activeUnread: Int {
        store.openConversationUnread(chat.id, active: isReadingForNotification && scenePhase == .active && canView)
    }

    private func readOpenConversation() {
        guard activeUnread > 0 else { return }
        store.markRead(chat.id, queueSync: native != nil)
    }

    // A durable queued operation can resume only in this same authorized,
    // foreground chat. Waiting for reception never loses the local read.
    private var readyRead: AutomaticRead? {
        guard !syncingRead, isReadingForNotification, scenePhase == .active,
              let native, !native.syncing, let lease = native.foregroundInboxScope(store: store),
              store.canStartConversationRead, store.unread(in: chat.id) == 0, canSend,
              let pending = store.snapshot.queuedReads?[chat.id] else { return nil }
        let request = AutomaticRead(operation: pending.operation, boundary: pending.boundary, lease: lease)
        return request == attemptedRead ? nil : request
    }

    private func submitAutomaticRead(_ request: AutomaticRead) {
        guard let native else { return }
        Task { @MainActor in
            guard readyRead == request else { return }
            attemptedRead = request
            syncingRead = true
            defer { syncingRead = false }
            _ = await store.syncConversationRead(request.boundary, confirmedThread: chat.id,
                                                 queuedOperation: request.operation, permitted: {
                isReadingForNotification && scenePhase == .active && canView &&
                    native.foregroundInboxScope(store: store) == request.lease && store.unread(in: chat.id) == 0
            }, using: native)
        }
    }

    private var canView: Bool { native.map { $0.messageInboxForDisplay === store } ?? true }

    private struct CloudFavoriteScope: Equatable {
        let account: String
        let thread: String
        let workspace: ObjectIdentifier
        let inbox: ObjectIdentifier
        let owner: ObjectIdentifier
        let lease: UUID
        let generation: UInt64
    }

    private struct CloudFavoriteSelection: Identifiable {
        let id = UUID()
        let scope: CloudFavoriteScope
        let copy: ChatCloudFavoriteCopy
    }

    private var cloudFavoriteScope: CloudFavoriteScope? {
        guard scenePhase == .active, canView, isReadingForNotification, let native,
              native.displayedFavoritesInbox === store, native.phase == .connected,
              let owner = native.link, native.receptionGeneration > 0,
              !PrivateThread(account: native.account, peer: chat.id).enabled else { return nil }
        return .init(account: native.account, thread: chat.id, workspace: .init(native), inbox: .init(store),
                     owner: .init(owner), lease: native.lease, generation: native.receptionGeneration)
    }

    private func canShowCloudFavorite(_ selection: CloudFavoriteSelection) -> Bool {
        cloudFavoriteSelection?.id == selection.id && cloudFavoriteScope == selection.scope &&
            selection.copy.key.threadID == chat.id &&
            !store.isRecalled(selection.copy.key) && !store.isRecalled(selection.copy.serviceKey)
    }

    private func reviewCloudFavorite(_ message: ChatMessage) {
        guard let native, let scope = cloudFavoriteScope, message.threadID == scope.thread else { return }
        guard !native.cloudFavoritesWriting, let copy = native.cloudFavoriteCopy(for: message, in: store),
              native.isCurrentCloudFavoriteCopy(copy, in: store) else {
            unavailableCloudFavorite = true
            return
        }
        composerFocused = false
        cloudFavoriteSelection = .init(scope: scope, copy: copy)
    }
    private var canSend: Bool {
        canView && store.canMessageIdentity(chat.id) &&
            (native.map { $0.connectedInboxLease(store: store) != nil } ?? true)
    }
    private func updateNotificationReader() {
        let isReading = isReadingForNotification
        if isReading { native?.prioritizeContactName(chat, in: store) }
        guard isReading, scenePhase == .active, let native,
              native.phase == .connected, native.inbox === store else {
            store.removeNotificationReader(notificationReader)
            return
        }
        store.observeNotificationReader(notificationReader, thread: chat.id)
    }



    private var composerDraftInput: ConversationComposerDraft {
        .init(text: composerDraft.text, quote: quoting, mentions: mentioning,
              mentionEveryone: mentioningEveryone, quotePartialText: quotingPartialText)
    }

    private func restoreComposerDraft() {
        let saved = store.savedComposerDraft(in: chat.id)
        composerDraft.revision = saved?.revision
        composerDraft.text = saved?.input.text ?? ""
        quoting = saved?.input.quote
        quotingPartialText = saved?.input.quotePartialText
        mentioning = saved?.input.mentions ?? []
        mentioningEveryone = saved?.input.mentionEveryone ?? false
        composerDraft.conflict = false
        composerDraft.notSaved = false
        restoredComposerDraft = true
    }

    private func saveComposerDraft() {
        if store.afterReceiveCommit(for: chat.id, { if canView { saveComposerDraft() } }) { return }
        // An assistant draft carries live source/provenance. It must never
        // come back as an ordinary editor after that authorization ends.
        switch store.writeComposerDraft(composerDraftInput, in: chat.id, expectedRevision: composerDraft.revision) {
        case .saved(let record):
            composerDraft.revision = record?.revision
            composerDraft.conflict = false
            composerDraft.notSaved = false
        case .stale:
            composerDraft.conflict = true
            composerDraft.notSaved = false
        case .unavailable:
            composerDraft.notSaved = true
        }
    }

    private func openGallery(_ key: MessageKey) {
        guard canView, scenePhase == .active,
              let entry = store.conversationGalleryEntry(for: key, in: chat.id, allowChannels: native != nil)
        else { return }
        composerFocused = false
        galleryEntry = entry
    }


    @State private var history = TimelineWindow<ChatMessage, MessageKey>(id: \.key, ordered: DemoStore.messageBefore)
    private var historyWindow: [ChatMessage] { history.rows }
    private var historyOlder: Bool { history.hasOlder }
    private var historyNewer: Bool { history.hasNewer }
    @State private var historyLoaded = false
    @State private var historyReadFailed = false
    @State private var didMarkIndexedHistoryRead = false

    private struct HistoryDemand: Equatable {
        let thread: String
        let revision: UUID
        let available: Bool
    }

    private var historyDemand: HistoryDemand {
        .init(thread: chat.id, revision: store.timelineRevision(for: chat.id),
              available: store.usesIndexedHistory && canView && scenePhase == .active)
    }

    private var messages: [ChatMessage] {
        store.usesIndexedHistory ? historyWindow : store.history(chat.id)
    }

    @State private var historyTask: Task<Void, Never>?
    @State private var historyBusy = false
    @State private var historyRequest: UUID?
    @State private var scrollState = TimelineScrollState()
    @State private var cachedTimelineItems: [TimelineDisplayItem] = []
    @State private var mediaGroupProbeToken = 0
    @State private var historyNeedsRefresh = false

    private func requestHistory(_ request: SQLiteInbox.WindowRequest,
                                apply: @escaping (SQLiteInbox.Window) -> Void,
                                notFound: (() -> Void)? = nil) {
        historyTask?.cancel()
        let token = UUID()
        historyRequest = token
        historyBusy = true
        historyTask = Task { @MainActor in
            defer {
                if historyRequest == token {
                    historyBusy = false
                    historyRequest = nil
                    if !Task.isCancelled, !scrollState.isScrolling, historyNeedsRefresh { updateHistory() }
                }
            }
            do {
                let result = try await store.loadTimeline(chat.id, request: request)
                guard !Task.isCancelled, historyRequest == token, canView else { return }
                historyReadFailed = false
                apply(result)
            } catch InboxError.invalidPayload {
                guard !Task.isCancelled, historyRequest == token, canView else { return }
                if let notFound { notFound() }
                else if !historyLoaded { historyReadFailed = true }
            } catch is CancellationError {
                // Token replacement or leaving the screen should be quiet.
                // An unexpected cancellation on an active first load should
                // remain actionable.
                if !Task.isCancelled, historyRequest == token, canView, !historyLoaded {
                    historyReadFailed = true
                }
            } catch {
                if !Task.isCancelled, historyRequest == token, canView { historyReadFailed = true }
            }
        }
    }

    private func cancelHistoryRead() {
        historyTask?.cancel()
        historyTask = nil
        historyRequest = nil
        historyBusy = false
    }

    private func didLoadFirstHistory() {
        historyLoaded = true
        guard initialSearchTarget == nil, !didMarkIndexedHistoryRead else { return }
        didMarkIndexedHistoryRead = true
        // Loading a page is not evidence that its rows were visible.
    }

    private func latestHistory(jump: Bool = false) {
        requestHistory(.latest) { page in
            history.reset(page.rows, older: page.hasOlder, newer: false)
            store.retainTimelineCache(historyWindow, in: chat.id)
            didLoadFirstHistory()
            if jump, let key = page.rows.last?.key {
                finishTimelinePosition(at: key, in: page.rows, placement: .latest, animated: true)
            }
        }
    }

    private func updateHistory() {
        guard historyDemand.available else { return }
        if historyLoaded && (scrollState.isScrolling || historyBusy) {
            historyNeedsRefresh = true
            return
        }
        historyNeedsRefresh = false
        if !historyLoaded {
            if let target = initialSearchTarget, !store.isRecalled(target) {
                requestHistory(.around(target)) { window in
                    history.reset(window.rows, older: window.hasOlder, newer: window.hasNewer)
                    didLoadFirstHistory()
                } notFound: { latestHistory() }
            } else { latestHistory() }
            return
        }
        requestHistory(.refresh(historyWindow, includeLatest: !historyNewer)) { result in
            if scrollState.isScrolling { historyNeedsRefresh = true; return }
            if historyNewer && result.rows.isEmpty { latestHistory(jump: true); return }
            history.refresh(result.rows, latest: result.latest, latestHasOlder: result.hasOlder,
                            following: scrollState.edge.nearLatest)
            compactHistory()
        }
    }

    private var historyWindowOverLimit: Bool {
        #if OFFLINE_UI_TEST_HOST
        if ProcessInfo.processInfo.arguments.contains(OfflineTimelineFixture.baselineFlag) { return false }
        #endif
        return history.exceedsLimit
    }

    private func compactHistory() {
        guard !scrollState.isScrolling, historyWindowOverLimit else { return }
        let anchor = scrollState.firstVisibleMessage
        let removedLeading = history.compact(keeping: anchor)
        store.retainTimelineCache(historyWindow, in: chat.id)
        if removedLeading, timelineJump == nil, !scrollState.edge.nearLatest, let anchor,
           historyWindow.contains(where: { $0.key == anchor }) {
            finishTimelinePosition(at: anchor, in: historyWindow, placement: .top, animated: false)
        }
    }

    private func revealStoredOlder() {
        guard store.usesIndexedHistory, historyOlder, historyLoaded, !historyBusy, !historyWindowOverLimit,
              canView, scenePhase == .active, timelineJump == nil,
              let first = historyWindow.first else { return }
        requestHistory(.older(first)) { page in
            guard historyWindow.first?.key == first.key else { return }
            history.extend(page.rows, direction: .older, more: page.hasOlder)
            guard !page.rows.isEmpty else { return }
            let currentAnchor = scrollState.firstVisibleMessage ?? first.key
            compactHistory()
            // While the finger is still down, scrollPosition maintains the
            // visible ID. For an idle/manual page, restore only one anchor.
            if !scrollState.isScrolling, timelineJump == nil {
                finishTimelinePosition(at: currentAnchor, in: historyWindow, placement: .top, animated: false)
            }
        }
    }

    private func revealStoredNewer() {
        guard historyNewer, !historyBusy, !historyWindowOverLimit, canView, scenePhase == .active, let last = historyWindow.last else { return }
        requestHistory(.newer(last)) { page in
            guard historyWindow.last?.key == last.key else { return }
            history.extend(page.rows, direction: .newer, more: page.hasNewer)
            compactHistory()
        }
    }

    private func historyScrollChanged(_ active: Bool) {
        guard scrollState.isScrolling != active else { return }
        scrollState.isScrolling = active
        guard !active else { return }
        compactHistory()
        if historyNeedsRefresh { updateHistory() }
    }

    private var readingSearchTarget: Bool { initialSearchTarget != nil && !dismissedSearchTarget }

    private func positionTimeline(at key: MessageKey, in rows: [ChatMessage],
                                  placement: TimelineJump.Placement, animated: Bool) {
        guard key.threadID == chat.id else { return }
        if store.usesIndexedHistory, !rows.contains(where: { $0.key == key }) {
            guard !store.isRecalled(key) else { return }
            requestHistory(.around(key)) { window in
                history.reset(window.rows, older: window.hasOlder, newer: window.hasNewer)
                finishTimelinePosition(at: key, in: window.rows, placement: placement, animated: animated)
            }
            return
        }
        finishTimelinePosition(at: key, in: rows, placement: placement, animated: animated)
    }

    private func finishTimelinePosition(at key: MessageKey, in rows: [ChatMessage],
                                        placement: TimelineJump.Placement, animated: Bool) {
        timeline.include(key, in: rows)
        scrollState.holdForJump()
        timelineJump = .init(key: key, placement: placement, animated: animated)
    }

    private func returnToLatest(_ rows: [ChatMessage], endingSearch: Bool) {
        if endingSearch {
            dismissedSearchTarget = true
        }
        highlightedOrigin = nil
        if store.usesIndexedHistory { latestHistory(jump: true); return }
        if let key = rows.last?.key { positionTimeline(at: key, in: rows, placement: .latest, animated: true) }
    }

    private func saveReadingPosition() {
        guard timeline.initialized, !readingSearchTarget, timelineJump == nil else { return }
        if scrollState.edge.nearLatest {
            store.rememberConversationReadingAnchor(nil, in: chat.id)
        } else if let firstVisibleMessage = scrollState.firstVisibleMessage {
            store.rememberConversationReadingAnchor(firstVisibleMessage, in: chat.id)
        }
    }

    private func searchPositionNotice(found: Bool, newest: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Label(found ? AppLanguage.text("搜索定位") : AppLanguage.text("原消息已撤回或不在本机"),
                  systemImage: found ? "scope" : "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(found ? Color.teal : Color.secondary)
            Spacer(minLength: 2)
            Button(action: newest) {
                Label(AppLanguage.text("回到最新"), systemImage: "arrow.down")
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.teal)
        }
        .padding(.horizontal, 14)
        .background(.regularMaterial)
    }

    var body: some View {
        Group {
            if canView {
                conversation
            } else {
                ContentUnavailableView(AppLanguage.text("账户已断开"), systemImage: "lock", description: Text(AppLanguage.text("重新连接后可查看会话。")))
                    .navigationTitle(AppLanguage.text("会话"))
            }
        }
        // Keep the first request attached to the destination, not to the
        // scroll view's empty/loading layout.
        .task(id: historyDemand) {
            if historyDemand.available { updateHistory() }
            else { cancelHistoryRead() }
        }
        .onChange(of: activeUnread) { _, count in
            if count > 0 { readOpenConversation() }
        }
        .onChange(of: readyRead) { _, request in
            if let request { submitAutomaticRead(request) }
        }
    }

    private var conversation: some View {
        let history = messages
        let importing = openingPhoto
        let searchAnchor = readingSearchTarget ? initialSearchTarget.flatMap {
            store.searchAnchor($0, in: chat.id, history: history)
        } : nil
        let timelineStart = store.usesIndexedHistory ? 0 : timeline.start(in: history)
        let latest = history.last?.key
        let accountLabel = native == nil ? AppLanguage.text("离线演示 · 内容仅保存在本机")
            : canView ? AppLanguage.text("授权账户 · 已连接") : AppLanguage.text("授权账户 · 已断开")
        let historyStatus: ConversationTimelineTableView.HistoryStatusKind? = {
            if historyReadFailed { return .failed }
            if store.usesIndexedHistory && !historyLoaded { return .loading }
            if history.isEmpty {
                if chat.isFileTransfer { return .emptyFileTransfer }
                if store.usesIndexedHistory { return .emptyIndexed }
            }
            return nil
        }()
        let items = cachedTimelineItems.isEmpty && !history.isEmpty
            ? groupedTimelineItems(rows: history, startIndex: timelineStart)
            : cachedTimelineItems
        let timelineCore = AnyView(ConversationTimelineTableView(
            chat: chat,
            store: store,
            native: native,
            scrollState: scrollState,
            accountLabel: accountLabel,
            historyStatus: historyStatus,
            showLoadOlder: timelineStart > 0 || (store.usesIndexedHistory && historyOlder),
            showLoadNewer: historyNewer,
            items: items,
            latestKey: latest,
            firstHistoryKey: historyWindow.first?.key,
            timelineInitialized: timeline.initialized,
            readingSearchTarget: readingSearchTarget,
            searchAnchor: searchAnchor,
            alignedSearchTarget: alignedSearchTarget,
            highlightedOrigin: highlightedOrigin,
            patWiggleKey: patWiggleKey,
            savingImageGroupID: savingImageGroupID,
            canView: canView,
            canSend: canSend,
            sceneActive: scenePhase == .active,
            isReadingForNotification: isReadingForNotification,
            multiSelecting: multiSelecting,
            multiSelectedKeys: multiSelectedKeys,
            textTranslations: translationStore.textTranslations,
            voiceTranscripts: translationStore.voiceTranscripts,
            timelineJump: timelineJump,
            onRetryHistoryRead: updateHistory,
            onLoadOlder: {
                if store.usesIndexedHistory { revealStoredOlder(); return }
                guard canView, scenePhase == .active, timelineJump == nil,
                      let previousFirst = timeline.revealOlder(in: history) else { return }
                positionTimeline(at: previousFirst, in: history, placement: .top, animated: false)
            },
            onLoadNewer: revealStoredNewer,
            onReachedTop: revealStoredOlder,
            onScrollChanged: historyScrollChanged,
            onAlignedSearchTarget: { alignedSearchTarget = $0 },
            onFinishedJump: { finishedID in
                if timelineJump?.id == finishedID {
                    timelineJump = nil
                    scrollState.finishedJump()
                }
            },
            onCollapseImageGroup: { groupID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    _ = expandedImageGroupIDs.remove(groupID)
                }
            },
            renderSingle: { message, anchor in
                let rowView: AnyView
                if store.isRecalled(message.serviceKey) {
                    rowView = AnyView(recalledConversationBubble(message))
                } else if message.isSystemNotice {
                    rowView = AnyView(systemNoticeRow(message, highlighted: anchor == message.key || highlightedOrigin == message.id))
                } else {
                    rowView = AnyView(conversationBubble(message, history: history, searchAnchor: anchor))
                }
                if multiSelecting {
                    let selected = multiSelectedKeys.contains(message.key)
                    return AnyView(
                        HStack(spacing: 10) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected ? Color.teal : Color.secondary)
                            rowView
                                .allowsHitTesting(false)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            toggleMultiSelection(message.key)
                        }
                    )
                }
                return rowView
            },
            renderImageGroup: { groupID, groupMessages, anchor in
                AnyView(imageGroupRow(groupID: groupID, messages: groupMessages, searchAnchor: anchor))
            }
        )
        .background(ChatWallpaperStore.shared.wallpaperView(for: chat.id)))
        let timelineStage1 = AnyView(timelineCore
        .onChange(of: history, initial: true) { _, nextHistory in
            let nextStart = store.usesIndexedHistory ? 0 : timeline.start(in: nextHistory)
            cachedTimelineItems = groupedTimelineItems(rows: nextHistory, startIndex: nextStart)
            mediaGroupProbeToken &+= 1
        }
        .onChange(of: timelineStart) { _, nextStart in
            cachedTimelineItems = groupedTimelineItems(rows: history, startIndex: nextStart)
        }
        .onChange(of: expandedImageGroupIDs) { _, _ in
            cachedTimelineItems = groupedTimelineItems(rows: history, startIndex: timelineStart)
        }
        .task(id: mediaGroupProbeToken) {
            guard !Task.isCancelled, canView, scenePhase == .active, let native else { return }
            let candidates = history.filter { msg in
                msg.imageGroupID == nil &&
                !probedMediaGroupKeys.contains(msg.key) &&
                (msg.attachedImage?.protectedPacket != nil || msg.attachedVideo?.protectedPacket != nil)
            }
            guard !candidates.isEmpty else { return }
            probedMediaGroupKeys.formUnion(candidates.map(\.key))
            let discovered = await native.extractMediaGroups(for: candidates)
            guard !Task.isCancelled, !discovered.isEmpty else { return }
            store.applyMediaGroupBackfill(discovered, in: chat.id)
        }
        .onChange(of: chat.id) { _, _ in
            probedMediaGroupKeys.removeAll()
            multiSelecting = false
            multiSelectedKeys.removeAll()
            entryJumpTarget = nil
            unreadWhileScrolledUp = 0
        }
        .task(id: chat.id) {
            if chat.id.hasSuffix("@kefu.openim") && store.currentTitle(chat) == chat.id {
                native?.prioritizeContactName(chat, in: store)
            }
            if let native, native.phase == .connected,
               !chat.isFileTransfer,
               chat.id.caseInsensitiveCompare(native.account) != .orderedSame,
               Chat.builtinFallback(for: chat.id) == nil,
               !Chat.isServerAvatarBuiltinPeer(chat.id) {
                native.schedulePeerStatusCheck([chat.id])
            }
            if isOfficialAccountChat, let native, native.phase == .connected {
                if case .success(let reply) = await native.callMobileFeature("biz_profile_v2", params: [
                    "biz_username": chat.id,
                    "page_size": 1,
                ]), let profile = reply.bizProfile {
                    bizProfile = profile
                    store.applyBusinessFollowStatus(chat.id, subscribed: profile.isSubscribed)
                }
            }
        }
        .task(id: history.isEmpty) {
            guard !Task.isCancelled, canView, !timeline.initialized, !history.isEmpty else { return }
            timeline.open(history, focus: searchAnchor)
            if let searchAnchor {
                positionTimeline(at: searchAnchor, in: history, placement: .center, animated: false)
            } else if !readingSearchTarget, let latest {
                positionTimeline(at: latest, in: history, placement: .latest, animated: false)
            }
            if !readingSearchTarget && entryUnreadCount > 0 && entryJumpTarget == nil {
                if let mentionKey = store.firstUnreadMentionKey(in: chat.id, unreadCount: entryUnreadCount, history: history) {
                    entryJumpTarget = (mentionKey, AppLanguage.text("有人@我"))
                } else if entryUnreadCount >= 8,
                          let unreadKey = store.firstUnreadMessageKey(in: chat.id, unreadCount: entryUnreadCount, history: history) {
                    entryJumpTarget = (unreadKey, AppLanguage.text("\(entryUnreadCount) 条新消息"))
                }
            }
        }
        .onChange(of: searchAnchor) { _, key in
            guard timeline.initialized, readingSearchTarget, let key else { return }
            positionTimeline(at: key, in: history, placement: .center, animated: false)
        }
        .onChange(of: latest) { previous, key in
            guard timeline.initialized, !readingSearchTarget, let key else { return }
            if !scrollState.nearLatest {
                if previous != nil, history.last?.outgoing == false {
                    unreadWhileScrolledUp += 1
                }
                return
            }
            guard !scrollState.isScrolling, timelineJump == nil,
                  scrollState.edge.shouldFollow(from: previous) else { return }
            positionTimeline(at: key, in: history, placement: .latest, animated: true)
        }
        .onChange(of: scrollState.nearLatest) { _, near in
            if near { unreadWhileScrolledUp = 0 }
        })
        let timelineStage2 = AnyView(timelineStage1
        .overlay(alignment: .topTrailing) {
            if let target = entryJumpTarget, timeline.initialized, !readingSearchTarget {
                HStack(spacing: 6) {
                    Button {
                        highlightedOrigin = target.key.serverOrLocalID
                        positionTimeline(at: target.key, in: history, placement: .top, animated: true)
                        entryJumpTarget = nil
                    } label: {
                        Label(target.label, systemImage: "arrow.up")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.teal)
                    }
                    .buttonStyle(.plain)
                    Button {
                        entryJumpTarget = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 2)
                .padding(.trailing, 14)
                .padding(.top, 10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            ReturnToLatestOverlay(
                scrollState: scrollState,
                initialized: timeline.initialized,
                readingSearchTarget: readingSearchTarget,
                historyNewer: historyNewer,
                jumping: timelineJump != nil,
                hasLatest: latest != nil,
                newMessageCount: unreadWhileScrolledUp
            ) {
                unreadWhileScrolledUp = 0
                returnToLatest(history, endingSearch: false)
            }
        }
        .sheet(isPresented: $showGroupVoicePicker) {
            if let native, native.canStartGroupVoice(chat, in: store) {
                GroupVoicePicker(workspace: native, store: store, chat: chat)
            }
        }
        .fullScreenCover(isPresented: Binding(get: { galleryEntry != nil }, set: { if !$0 { galleryEntry = nil } }),
                         onDismiss: {
            let origin = galleryOrigin
            galleryOrigin = nil
            guard let origin, canView, scenePhase == .active,
                  store.conversationGalleryEntry(for: origin, in: chat.id, allowChannels: native != nil) != nil
            else { return }
            highlightedOrigin = origin.serverOrLocalID
            positionTimeline(at: origin, in: messages, placement: .center, animated: true)
        }) {
            ConversationMediaGallery(chat: chat, store: store, workspace: native, entry: $galleryEntry) { key in
                galleryOrigin = key
                galleryEntry = nil
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if readingSearchTarget {
                VStack(spacing: 0) {
                    searchPositionNotice(found: searchAnchor != nil) {
                        returnToLatest(messages, endingSearch: true)
                    }
                }
            }
        })
        let timelineStage3 = AnyView(timelineStage2
        .onAppear {
            if entryUnreadCount == 0 {
                entryUnreadCount = store.unread(in: chat.id)
            }
            if !restoredComposerDraft { restoreComposerDraft() }
            syncTypingContext()
            isReadingForNotification = true
            updateNotificationReader()
            readOpenConversation()
        }
        .onDisappear {
            typingController?.stop()
            cancelHistoryRead()
            saveComposerDraft()
            saveReadingPosition()
            isReadingForNotification = false
            attemptedRead = nil
            cloudFavoriteSelection = nil
            unavailableCloudFavorite = false
            store.removeNotificationReader(notificationReader)
            careModeSpeech.stop()
        }
        .onChange(of: cloudFavoriteSelection.map(canShowCloudFavorite) ?? false) { _, visible in
            if !visible { cloudFavoriteSelection = nil }
        }
        .onChange(of: composerDraft.text) { _, newValue in
            if restoredComposerDraft {
                typingController?.onDraftInput(newValue)
            }
        }
        .onChange(of: chat.id) { _, _ in syncTypingContext() }
        .onChange(of: canSend) { _, _ in syncTypingContext() }
        .onChange(of: native?.phase) { _, _ in syncTypingContext() }
        .onChange(of: scenePhase) {
            syncTypingContext()
            updateNotificationReader()
            if scenePhase != .active {
                attemptedRead = nil
                multiSelecting = false
                multiSelectedKeys.removeAll()
                if isReadingForNotification { saveComposerDraft() }
                saveReadingPosition()
                pending = nil
                confirmEveryoneSend = false
                queuedCancellationError = nil
                cloudFavoriteSelection = nil
                unavailableCloudFavorite = false
                careModeSpeech.stop()
            }
        })
        let timelineView = AnyView(timelineStage3
        .navigationTitle(remoteTypingTitle ?? resolvedConversationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isOfficialAccountChat, let native {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        OfficialAccountProfileView(
                            bizUsername: chat.id,
                            displayTitle: resolvedConversationTitle,
                            workspace: native,
                            store: store
                        )
                    } label: {
                        Label(AppLanguage.text("公众号资料"), systemImage: "person")
                    }
                }
            }
            if remoteTypingTitle == nil && (chat.id.hasSuffix("@kefu.openim") || chat.id.hasSuffix("@openim")) {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(store.currentTitle(chat))
                            .font(.headline)
                            .lineLimit(1)
                        WeComBadge(
                            corpName: store.snapshot.directory?.contacts[chat.id]?.corpName,
                            fallback: chat.id.hasSuffix("@kefu.openim") ? "微信客服" : "企业微信"
                        )
                    }
                }
            }
            if multiSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(AppLanguage.text("取消")) {
                        multiSelecting = false
                        multiSelectedKeys.removeAll()
                    }
                }
            }
            if let native, native.voiceDialSelection(for: chat, in: store) != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    VoiceDialButton(workspace: native, store: store, chat: chat, iconOnly: true)
                }
            }
            if let native, canView, chat.group, GroupCreationDraft.validRoom(chat.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        GroupManagementPanel(chat: chat, store: store, workspace: native)
                    } label: { Label(AppLanguage.text("群管理"), systemImage: "person.2") }
                }
            }
            if let native, canSend, !chat.group, !chat.isFileTransfer, ThreadPreferences.validThread(chat.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        ThreadPreferencesPanel(chat: chat, store: store, workspace: native)
                    } label: { Label(AppLanguage.text("聊天设置"), systemImage: "ellipsis.circle") }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let native, !canSend, !chat.group, !chat.isFileTransfer {
                    NavigationLink {
                        ContactRemovalPanel(chat: chat, store: store, workspace: native)
                    } label: {
                        Label("核对好友状态", systemImage: "person.crop.circle.badge.questionmark")
                    }
                } else {
                Menu {
                    if let native, native.canStartGroupVoice(chat, in: store) {
                        Button {
                            showGroupVoicePicker = true
                        } label: {
                            Label(AppLanguage.text("发起群通话"), systemImage: "phone")
                        }
                    }
                    if store.canReadLocalThread(chat.id) {
                        Button {
                            composerFocused = false
                            showMultiSearch = true
                        } label: {
                            Label(AppLanguage.text("多维查找聊天内容"), systemImage: "magnifyingglass")
                        }
                        NavigationLink {
                            ChatWallpaperPickerView(threadID: chat.id)
                        } label: {
                            Label(AppLanguage.text("当前聊天背景"), systemImage: "photo.on.rectangle.angled")
                        }
                        NavigationLink {
                            ConversationMediaShelf(chat: chat, store: store, workspace: native) { thread, key in
                                Conversation(chat: thread, store: store, native: native, initialSearchTarget: key)
                            }
                        } label: {
                            Label(AppLanguage.text("聊天文件与媒体"), systemImage: "photo.on.rectangle")
                        }
                    }
                    if native != nil, canSend, let boundary = store.cachedConversationReadBoundary(chat.id) {
                        if let result = store.lastConversationRead(chat.id)?.result(for: boundary),
                           result != .notSubmitted {
                            Button {
                                readFeedback = result.message
                                showReadFeedback = true
                            } label: { Label("查看已读同步结果", systemImage: "info.circle") }
                            .disabled(syncingRead)
                        } else {
                            Button {
                                composerFocused = false
                                readBoundary = boundary
                                confirmReadSync = true
                            } label: {
                                Label(syncingRead ? "正在同步已读…" : "同步已读到微信", systemImage: "checkmark.bubble")
                            }
                            .disabled(syncingRead)
                        }
                    }
                    Button {
                        composerFocused = false
                        shareLink = true
                    } label: { Label("分享链接", systemImage: "link") }
                    Button {
                        composerFocused = false
                        shareMusic = true
                    } label: { Label("音乐卡片", systemImage: "music.note") }
                    if native != nil {
                        Button {
                            composerFocused = false
                            chooseContactCard = true
                        } label: { Label("发送名片", systemImage: "person.crop.rectangle") }
                        .disabled(sendingContactCard || !canSend)
                        if chat.group {
                            Button {
                                composerFocused = false
                                groupNoteEditorTarget = GroupNoteEditorTarget(existingNote: nil)
                            } label: { Label(AppLanguage.text("发起接龙"), systemImage: "list.number") }
                            .disabled(!canSend)
                        }
                    }
                    Button {
                        composerFocused = false
                        showLocationPicker = true
                    } label: { Label(AppLanguage.text("发送位置"), systemImage: "mappin.and.ellipse") }
                    .disabled(!canSend)
                    Button {
                        composerFocused = false
                        showLiveLocation = true
                    } label: { Label(AppLanguage.text("共享实时位置"), systemImage: "location.circle") }
                    .disabled(!canSend)
                    Button {
                        composerFocused = false
                        chooseSticker = true
                    } label: { Label(AppLanguage.text("表情"), systemImage: "face.smiling") }
                    Button {
                        composerFocused = false
                        showQuickReplies = true
                    } label: { Label(AppLanguage.text("快捷回复"), systemImage: "text.bubble") }
                    Button {
                        composerFocused = false
                        recordingVoice = true
                    } label: { Label("语音消息", systemImage: "mic") }
                    .disabled(native?.voiceDisplay != nil || voiceSendTask != nil || store.voiceSendProgress != nil)
                    Button {
                        composerFocused = false
                        pickVideoOriginal = false
                        chooseVideo = true
                    } label: { Label("添加压缩视频", systemImage: "video") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    if native != nil {
                        Button {
                            composerFocused = false
                            chooseOriginalPhoto = true
                        } label: { Label("添加原图", systemImage: "photo.on.rectangle") }
                        .disabled(openingPhoto || store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                        Button {
                            composerFocused = false
                            pickVideoOriginal = true
                            chooseVideo = true
                        } label: { Label("添加原视频", systemImage: "film") }
                        .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    }
                    Button {
                        composerFocused = false
                        fileImportMode = .automatic
                        chooseFile = true
                    } label: { Label("从「文件」选取附件", systemImage: "doc.on.doc") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    if native != nil {
                        Button {
                            composerFocused = false
                            fileImportMode = .originalMedia
                            chooseFile = true
                        } label: { Label("从「文件」添加原图与原视频", systemImage: "photo.on.rectangle.angled") }
                        .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    }
                    Button {
                        composerFocused = false
                        fileImportMode = .originalFiles
                        chooseFile = true
                    } label: { Label("从「文件」按原文件添加", systemImage: "doc") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                    Button {
                        composerFocused = false
                        showAttachmentPaste = true
                    } label: { Label("粘贴附件", systemImage: "document.on.clipboard") }
                    .disabled(store.attachmentBatchProgress != nil || attachmentSendTask != nil)
                } label: {
                    if importingFile || importingVideo { ProgressView() }
                    else { Image(systemName: "paperclip").font(.body.weight(.medium)) }
                }
                .disabled(importingFile || importingVideo || !canSend)
                .accessibilityLabel(native == nil ? "添加附件" : "会话与附件操作")
                }
            }
        }
        .alert("同步已读到微信？", isPresented: $confirmReadSync, presenting: readBoundary) { boundary in
            Button("同步此会话") { submitReadSync(boundary) }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: { boundary in
            Text(AppLanguage.text("thread.read.scope", defaultValue: "将「\(store.currentTitle(chat))」同步为已读，截至 \(Date(timeIntervalSince1970: TimeInterval(boundary.throughTime)).formatted(date: .abbreviated, time: .shortened))。不会同步其他会话。"))
        }
        .alert("已读同步", isPresented: $showReadFeedback) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text(readFeedback ?? "")
        }
        .alert(AppLanguage.text("重新载入本机草稿？"), isPresented: $confirmReloadComposer) {
            Button(AppLanguage.text("载入"), role: .destructive) {
                guard canSend, scenePhase == .active else { return }
                restoreComposerDraft()
            }
            Button(AppLanguage.text("取消"), role: .cancel) {}
        } message: {
            Text(AppLanguage.text("将替换此编辑框中尚未保存的内容，不会发送消息。"))
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { confirmReadSync = false; readBoundary = nil }
        })
        let timelineBase = timelineView
        let insetBase = AnyView(timelineBase.safeAreaInset(edge: .bottom) {
            if canSend {
            VStack(alignment: .leading, spacing: 3) {
                if let draft = store.attachmentDraft(in: chat.id) {
                    Button {
                        openAttachmentReview(draft)
                    } label: {
                        HStack(spacing: 9) {
                            Label(AppLanguage.text("media.attachment.draft", defaultValue: "附件草稿 · \(draft.items.count) 项"), systemImage: "paperclip")
                            Spacer(minLength: 5)
                            Text("编辑").fontWeight(.semibold)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .font(.footnote)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let progress = store.attachmentBatchProgress, progress.recipient == chat.id {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.confirmed), total: Double(progress.total)) {
                            Text(AppLanguage.text("media.attachment.progress", defaultValue: "发送已确认 \(progress.confirmed)/\(progress.total) 项")).font(.footnote)
                        }
                        Button("停止后续") { attachmentSendTask?.cancel() }
                            .font(.footnote).frame(minHeight: 44)
                            .disabled(attachmentSendTask == nil)
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let progress = store.voiceSendProgress, progress.recipient == chat.id, progress.total > 1 {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(progress.confirmed), total: Double(progress.total)) {
                            Text(AppLanguage.text("media.voice.progress", defaultValue: "语音已确认 \(progress.confirmed)/\(progress.total) 段")).font(.footnote)
                        }
                        Button("停止后续") { voiceSendTask?.cancel() }
                            .font(.footnote).frame(minHeight: 44)
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let native, let progress = native.diskFileProgress, progress.recipient == chat.id {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            if progress.isDeterminate {
                                ProgressView(value: Double(progress.bytes), total: Double(progress.total)) {
                                    Text(progress.title).font(.footnote)
                                }
                            } else {
                                ProgressView { Text(progress.title).font(.footnote) }
                            }
                        }
                        if progress.stage < 5 {
                            Button(AppLanguage.text("取消")) { native.cancelDiskFileSend(in: chat.id) }
                                .font(.footnote)
                                .frame(minHeight: 44)
                        }
                    }
                    .padding(.horizontal, 10)
                    .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let quoting {
                    HStack(spacing: 8) {
                        Image(systemName: "quote.bubble").foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        let quoteLabel: String = {
                            if let partial = quotingPartialText, !partial.isEmpty {
                                return AppLanguage.text("引用部分内容：") + partial
                            }
                            return store.quoteOriginal(quoting)?.body ?? AppLanguage.text("原消息已不可引用")
                        }()
                        Text(verbatim: WeChatEmojiDisplay.bundled.render(quoteLabel))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button {
                            self.quoting = nil
                            self.quotingPartialText = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(AppLanguage.text("移除引用"))
                    }
                    .padding(.leading, 12)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                if mentioningEveryone {
                    Button { mentioningEveryone = false } label: {
                        Label("@所有人", systemImage: "xmark.circle")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 10).frame(minHeight: 44)
                            .background(.orange.opacity(0.15), in: Capsule())
                    }
                    .accessibilityHint(AppLanguage.text("移除全体提醒"))
                } else if !mentioning.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(mentioning, id: \.self) { id in
                                let member = store.mentionChoices(chat.id).first { $0.id == id }
                                Button { mentioning.removeAll { $0 == id } } label: {
                                    Label("@" + (member?.displayName ?? id), systemImage: "xmark.circle")
                                        .font(.footnote)
                                        .padding(.horizontal, 8)
                                        .frame(minHeight: 44)
                                        .background(.teal.opacity(0.12), in: Capsule())
                                }
                                .accessibilityHint(AppLanguage.text("移除此提及"))
                            }
                        }
                    }
                }
                if multiSelecting {
                    multiSelectToolBar
                } else if isOfficialAccountChat && !effectiveBizMenus.isEmpty && !bizShowKeyboard {
                    OfficialAccountBottomMenuBar(
                        buttons: effectiveBizMenus,
                        onSelect: { button in
                            handleBizMenuTap(button)
                        },
                        onShowKeyboard: {
                            bizShowKeyboard = true
                        }
                    )
                } else {
                    HStack(alignment: .bottom, spacing: 6) {
                        if isOfficialAccountChat && !effectiveBizMenus.isEmpty {
                            Button {
                                composerFocused = false
                                bizShowKeyboard = false
                            } label: {
                                Image(systemName: "line.3.horizontal.circle")
                                    .font(.title3.weight(.semibold))
                                    .frame(minWidth: 36, minHeight: 44)
                            }
                            .accessibilityLabel(AppLanguage.text("切换到自定义菜单"))
                        }
                        ConversationComposerInputSection(
                            chat: chat,
                            store: store,
                            native: native,
                            canSend: canSend,
                            scenePhase: scenePhase,
                            isReadingForNotification: isReadingForNotification,
                            restoredComposerDraft: restoredComposerDraft,
                            importing: importing,
                            openingPhoto: openingPhoto,
                            importingVideo: importingVideo,
                            importingFile: importingFile,
                            hasAttachmentSendTask: attachmentSendTask != nil,
                            hasVoiceSendTask: voiceSendTask != nil,
                            typeSize: typeSize,
                            quoting: quoting,
                            quotingPartialText: quotingPartialText,
                            mentioning: mentioning,
                            mentioningEveryone: mentioningEveryone,
                            composerDraft: composerDraft,
                            selectedPhotos: $selectedPhotos,
                            chooseMembers: $chooseMembers,
                            chooseSticker: $chooseSticker,
                            recordingVoice: $recordingVoice,
                            confirmReloadComposer: $confirmReloadComposer,
                            showQuickReplies: $showQuickReplies,
                            composerFocused: $composerFocused,
                            permitsCombinedText: permitsCombinedText,
                            importProviders: importProviders,
                            sendAttachmentsFromComposer: sendAttachmentsFromComposer,
                            prepareTextSend: { text in
                                typingController?.onMessageSent(sentText: true)
                                prepare(.compose(text.text, text.quote, text.mentions, everyone: text.mentionEveryone))
                            },
                            saveComposerDraft: saveComposerDraft
                        )
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 7)
            .background(.thinMaterial)
            .navigationDestination(isPresented: $showWeRunFromBiz) {
                CardAndWeRunPanel(store: store, workspace: native)
            }
            .navigationDestination(item: $tingCategoryToOpen) { card in
                TingCategoryDetailView(card: card, workspace: native, player: cardTingPlayer)
            }
            .navigationDestination(item: $dueReminderDestination) { dest in
                Conversation(chat: dest.chat, store: store, native: native, initialSearchTarget: dest.target)
            }
            .navigationDestination(isPresented: $showMyWeRunHome) {
                WeRunUserHomeView(
                    target: WeRunHomeNavTarget(
                        username: store.snapshot.account,
                        displayName: native?.accountDisplayName ?? store.snapshot.account,
                        initialSteps: 0,
                        initialRank: 0,
                        initialLikeCount: 0,
                        initialIsLiked: false,
                        initialCoverUrl: nil,
                        rankId: nil,
                        initialDonationUrl: nil
                    ),
                    store: store,
                    workspace: native
                )
            }
            .sheet(item: $bizOpenURL) { url in
                WeChatWebViewerSheet(initialURL: url, workspace: native)
            }
            .alert(
                AppLanguage.text("公众号菜单"),
                isPresented: Binding(
                    get: { bizActionNotice != nil },
                    set: { if !$0 { bizActionNotice = nil } }
                )
            ) {
                Button(AppLanguage.text("知道了"), role: .cancel) { bizActionNotice = nil }
            } message: {
                Text(bizActionNotice ?? "")
            }
            .overlay(alignment: .top) {
                if attachmentDropTarget {
                    Label("松开以添加到附件草稿", systemImage: "paperclip")
                        .font(.footnote.weight(.medium))
                        .padding(9)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onDrop(of: ProviderAttachmentBatch.contentTypes, isTargeted: $attachmentDropTarget, perform: importProviders)
            } else {
                let businessKind = store.snapshot.directory?.contacts[chat.id]?.businessKind
                let isOfficialOrService = businessKind == .service || businessKind == .official ||
                    ConversationCategory.peerFamily(chat.id) == 3 || chat.id == "weixinguanhaozhushou"
                let removedLabel = isOfficialOrService
                    ? "未关注该服务号/公众号，仍可查看推送消息"
                    : "已移出通讯录，仍可查看聊天记录"
                Label(chat.group
                      ? (store.isGroupDeparted(chat.id) ? "已退出群聊，仍可查看本机聊天记录" : "退出结果待核对，暂不发送新消息")
                      : (store.isContactRemoved(chat.id) ? removedLabel : "删除结果待确认，暂不发送新消息"),
                      systemImage: "text.bubble")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal)
                    .background(.thinMaterial)
            }
        })
        let baseView = AnyView(insetBase
        .task(id: selectedPhotos) { await preparePhotos(selectedPhotos, original: false) }
        .photosPicker(isPresented: $chooseOriginalPhoto, selection: $selectedOriginalPhotos,
                      maxSelectionCount: ReviewedPictureBatch.limit, selectionBehavior: .ordered,
                      matching: .images, preferredItemEncoding: .current)
        .task(id: selectedOriginalPhotos) { await preparePhotos(selectedOriginalPhotos, original: true) }
        .photosPicker(isPresented: $chooseVideo, selection: $selectedVideos,
                      maxSelectionCount: ReviewedVideoBatch.limit, selectionBehavior: .ordered,
                      matching: .videos, preferredItemEncoding: .current)
        .task(id: selectedVideos) { await prepareVideos(selectedVideos, original: pickVideoOriginal) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                pendingRecall = nil
                confirmRecall = false
                selectedPhotos = []
                selectedOriginalPhotos = []
                chooseOriginalPhoto = false
                showAttachmentPaste = false
                attachmentDropTarget = false
                attachmentReview = nil
                reviewedComposerText = nil
                attachmentSendTask?.cancel()
                photoImportID = nil
                openingPhoto = false
                clearFileSelection()
                selectedVideos = []
                chooseVideo = false
                videoImportRequest = nil
                importingVideo = false
                chooseSticker = false
                shareLink = false
                shareMusic = false
                inspectingMusicTarget = nil
                prefillMusicCard = nil
                linkToOpen = nil
                forwardedSelection = nil
                plainForwardSelection = nil
                avatarProfile = nil
                chooseContactCard = false
                confirmSendContactCard = false
                pendingContactCardTarget = nil
                stickerPreview = nil
                recordingVoice = false
                voiceSendTask?.cancel()
                playingVoice = nil
                galleryEntry = nil
                galleryOrigin = nil
                confirmReloadComposer = false
            }
        }
        .onDisappear {
            fileTask?.cancel(); attachmentSendTask?.cancel(); voiceSendTask?.cancel()
        }
        .fileImporter(isPresented: $chooseFile, allowedContentTypes: [.data], allowsMultipleSelection: true) { selection in
            switch selection {
            case .success(let urls): readFiles(urls, mode: fileImportMode)
            case .failure: fileError = AppLanguage.text("无法从「文件」读取附件。")
            }
        })
        let midSheets1 = AnyView(baseView
        .sheet(isPresented: $showAttachmentPaste) {
            VStack(alignment: .center, spacing: 14) {
                Text("粘贴附件").font(.headline)
                Text(AppLanguage.text("media.attachment.paste", defaultValue: "将支持的图片、视频或文件加入「\(store.currentTitle(chat))」的草稿，不会发送。"))
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                PasteButton(supportedContentTypes: ProviderAttachmentBatch.contentTypes) { providers in
                    showAttachmentPaste = false
                    _ = importProviders(providers)
                }
                .controlSize(.large)
                .disabled(!canSend)
                Button(AppLanguage.text("取消")) { showAttachmentPaste = false }
            }
            .padding(24)
            .presentationDetents([.medium])
        }
        .sheet(item: $avatarProfile) { peer in
            if canView {
                NavigationStack { DirectoryDetail(chat: peer, store: store, workspace: native) }
            }
        }
        .sheet(item: $plainForwardSelection) { selected in
            if let native, canView { PlainForwardPanel(selection: selected, store: store, workspace: native) }
        }
        .sheet(item: $forwardedSelection) { entry in
            ForwardedPanel(key: entry.id, store: store, workspace: native)
        }
        .sheet(item: $paymentSelection) { selected in
            PaymentDetailSheet(selection: selected, store: store, workspace: native)
        }
        .modifier(GroupNoteSheetModifier(
            target: $groupNoteEditorTarget,
            chatID: chat.id,
            store: store,
            native: native
        ))
        .modifier(BatchExportSheetModifier(
            target: $batchExportTarget,
            chatTitle: store.currentTitle(chat),
            messages: messages,
            store: store,
            workspace: native
        ))
        .sheet(isPresented: $chooseContactCard) {
            if let native {
                ContactCardPickerSheet(store: store, workspace: native) { selected in
                    pendingContactCardTarget = selected
                    confirmSendContactCard = true
                }
            }
        }
        .modifier(ConversationMobileFeatureSheets(
            chatID: chat.id,
            store: store,
            native: native,
            showLocationPicker: $showLocationPicker,
            showLiveLocation: $showLiveLocation,
            ocrTargetImage: $ocrTargetImage,
            pinnedTopNotice: $pinnedTopNotice,
            locationNotice: $favoriteNotice
        ))
        .safeAreaInset(edge: .top, spacing: 0) {
            if chat.group, !pinnedTopMessages.isEmpty {
                PinnedMessageBanner(
                    items: pinnedTopMessages,
                    name: { pinnedSenderName($0) }
                ) { showPinnedSheet = true }
            }
        }
        .sheet(isPresented: $showPinnedSheet) {
            PinnedMessagesSheet(
                roomID: chat.id,
                native: native,
                items: $pinnedTopMessages,
                name: { pinnedSenderName($0) }
            )
        }
        .task(id: chat.id) { await reloadPinnedTopMessages() }
        .alert(
            AppLanguage.text("安全风险提示"),
            isPresented: Binding(
                get: { riskFileConfirmTarget != nil },
                set: { if !$0 { riskFileConfirmTarget = nil } }
            )
        ) {
            if let target = riskFileConfirmTarget {
                Button(AppLanguage.text("仍要打开"), role: .destructive) {
                    riskFileConfirmTarget = nil
                    filePreview = .init(key: target)
                }
            }
            Button(AppLanguage.text("取消"), role: .cancel) {
                riskFileConfirmTarget = nil
            }
        } message: {
            Text(AppLanguage.text("微信安全检测提示该文件可能存在风险，请确认来源可信后再打开。"))
        }
        .sheet(item: $cardFriendTarget) { target in
            if let native {
                ContactCardAddFriendSheet(
                    card: target.card,
                    peer: target.peer,
                    messageID: target.messageID,
                    packet: target.packet,
                    workspace: native,
                    store: store
                )
            }
        })
        let midSheets = AnyView(midSheets1
        .alert("发送联系人名片？", isPresented: $confirmSendContactCard, presenting: pendingContactCardTarget) { target in
            Button("发送") {
                performSendContactCard(target)
            }
            Button(AppLanguage.text("取消"), role: .cancel) {
                pendingContactCardTarget = nil
            }
        } message: { target in
            Text("将把「\(target.title)」的名片发送给「\(store.currentTitle(chat))」。")
        }
        .sheet(isPresented: $shareLink) {
            LinkComposePanel(recipient: store.currentTitle(chat), simulated: native == nil) { card in
                guard shareLink, canSend, scenePhase == .active else { return }
                shareLink = false
                Task {
                    guard canSend, scenePhase == .active else { return }
                    let driver: any LinkSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    if !(await store.sendLink(card, to: chat.id, confirmedRecipient: chat.id, using: driver)) {
                        linkNotice = AppLanguage.text("无法保存链接卡片的发送状态。请先检查会话，避免重复发送。")
                    }
                    if canView { returnToLatest(messages, endingSearch: readingSearchTarget) }
                }
            }
        }
        .sheet(isPresented: $shareMusic, onDismiss: { prefillMusicCard = nil }) {
            MusicCardComposePanel(
                recipient: store.currentTitle(chat),
                simulated: native == nil,
                initialCard: prefillMusicCard
            ) { card in
                guard shareMusic, canSend, scenePhase == .active else { return }
                shareMusic = false
                prefillMusicCard = nil
                Task {
                    guard canSend, scenePhase == .active else { return }
                    let driver: any LinkSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    if !(await store.sendLink(card, to: chat.id, confirmedRecipient: chat.id, using: driver)) {
                        linkNotice = AppLanguage.text("无法保存音乐卡片的发送状态。请先检查会话，避免重复发送。")
                    }
                    if canView { returnToLatest(messages, endingSearch: readingSearchTarget) }
                }
            }
        }
        .sheet(item: $inspectingMusicTarget) { target in
            MusicCardRawInspectorPanel(
                card: target.card,
                onCloneToCompose: canSend ? { cloned in
                    inspectingMusicTarget = nil
                    prefillMusicCard = cloned
                    shareMusic = true
                } : nil
            )
        }
        .fullScreenCover(item: $linkToOpen) { selection in
            if canView, store.isCurrentWebLink(selection) {
                LinkOpenPanel(link: selection, workspace: native, scene: chat.group ? .groupChat : .directChat,
                              peerID: chat.id, prefersReader: opensArticleReader)
            } else {
                ContentUnavailableView("此链接已不可打开", systemImage: "lock")
            }
        }
        .fullScreenCover(item: $miniProgramToOpen) { launch in
            MiniProgramLaunchSheet(launch: launch, workspace: native) { url in
                showWebLink(ChatWebLink(id: MessageKey(threadID: chat.id, serverOrLocalID: launch.id), source: .plain(url.absoluteString), address: url))
            }
        }
        .sheet(item: $cloudFavoriteSelection) { selection in
            if let native, canShowCloudFavorite(selection) {
                ChatCloudFavoriteCopyReview(account: selection.scope.account, copy: selection.copy,
                                            permitted: { canShowCloudFavorite(selection) }) { touch in
                    guard !Task.isCancelled, canShowCloudFavorite(selection),
                          native.isCurrentCloudFavoriteCopy(selection.copy, in: store)
                    else { return .init(outcome: .notSubmitted, id: nil) }
                    if let touch {
                        guard selection.copy.content.command == nil, touch.account == selection.scope.account,
                              touch.peer == selection.copy.key.threadID, touch.sender == selection.copy.sender,
                              touch.outgoing == selection.copy.outgoing,
                              touch.serverID == UInt64(selection.copy.serviceKey.serverOrLocalID)
                        else { return .init(outcome: .notSubmitted, id: nil) }
                        let result = try await native.writeCloudFavoriteReceipt(.touchChat(touch), in: store)
                        if result.outcome == .accepted, canShowCloudFavorite(selection) { native.cloudFavoritesHint = UUID() }
                        return result
                    }
                    if let command = selection.copy.content.command {
                        return try await native.writeCloudFavoriteReceipt(command, in: store)
                    }
                    return try await native.saveChatFavorite(selection.copy, in: store)
                }
            }
        }
        .sheet(isPresented: $chooseSticker) {
            StickerComposePanel(
                recipient: store.currentTitle(chat),
                chatID: chat.id,
                simulated: native == nil,
                workspace: native,
                quotePreview: quotingPartialText ?? quoting.flatMap { store.quoteOriginal($0)?.body }
            ) { sticker in
                guard chooseSticker, canSend else { return }
                let activeQuote = quoting
                let activePartial = quotingPartialText
                chooseSticker = false
                Task {
                    let driver: any StickerSubmissionDriver
                    if let native { driver = native } else { driver = FixtureTextDriver() }
                    if await store.sendSticker(sticker, to: chat.id, confirmedRecipient: chat.id,
                                               quoting: activeQuote, quotePartialText: activePartial,
                                               using: driver) {
                        if let activeQuote, quoting == activeQuote {
                            quoting = nil
                            quotingPartialText = nil
                        }
                    } else {
                        stickerError = true
                    }
                    if canView { returnToLatest(messages, endingSearch: readingSearchTarget) }
                }
            }
        })
        let composerStage1 = AnyView(midSheets
        .sheet(item: $stickerPreview) { selection in
            StickerPreviewPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(item: $quoteMediaPreview) { selection in
            if let native, canView, selection.key.threadID == chat.id {
                if selection.image {
                    PicturePreviewPanel(key: selection.key, store: store, workspace: native, quoted: true,
                                        permits: { canView && selection.key.threadID == chat.id })
                } else {
                    StickerPreviewPanel(key: selection.key, store: store, workspace: native,
                                        allowsLibraryChanges: false, quoted: true,
                                        permits: { canView && selection.key.threadID == chat.id })
                }
            } else {
                ContentUnavailableView("引用媒体已不可查看", systemImage: "lock")
            }
        }
        .sheet(isPresented: $recordingVoice) {
            VoiceComposePanel(
                recipient: store.currentTitle(chat),
                simulated: native == nil,
                quotePreview: quotingPartialText ?? quoting.flatMap { store.quoteOriginal($0)?.body },
                onRecordingChanged: { typingController?.onRecordingChanged($0) }
            ) { recording in
                performSendVoiceRecording(recording)
            }
        }
        .sheet(item: $partialQuoteSheetMessage) { targetMsg in
            PartialQuotePickerSheet(
                fullText: store.copyableChatText(targetMsg) ?? targetMsg.body
            ) { selected in
                guard canView, store.quoteOriginal(targetMsg.key) != nil else { return }
                quoting = targetMsg.key
                quotingPartialText = selected
                composerFocused = true
            }
        }
        .sheet(item: $playingVoice) { selection in
            VoicePlaybackPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(item: $sentMediaPreview) { ref in
            SentMediaPreviewPanel(reference: ref, store: store) {
                canView && (ref.kind != .voice && ref.kind != .video || native?.voiceDisplay == nil)
            }
        }
        .sheet(item: $attachmentReview, onDismiss: { reviewedComposerText = nil }) { media in
            let text = reviewedComposerText
            let quotePreview = (text?.quotePartialText ?? quotingPartialText) ?? (text?.quote ?? quoting).flatMap { store.quoteOriginal($0)?.body }
            ConversationAttachmentReview(draft: media, recipient: store.currentTitle(chat), simulated: native == nil,
                                         text: text, quotePreview: quotePreview,
                                         textPermitted: text.map(permitsCombinedText) ?? false) { order in
                guard scenePhase == .active, canSend, attachmentReview?.id == media.id else { return }
                if !store.editAttachmentDraft(in: chat.id, revision: media.id, order: order) {
                    attachmentError = AppLanguage.text("附件已更新，请重新核对。")
                }
                attachmentReview = nil
            } submit: { order, includeText, mergeAsImageGroup in
                guard attachmentReview?.id == media.id, !includeText || text != nil else { return }
                beginAttachmentSend(media, order: order, text: includeText ? text : nil,
                                    mergeAsImageGroup: mergeAsImageGroup)
            }
        }
        .alert(
            AppLanguage.text("保存图片"),
            isPresented: Binding(
                get: { imageGroupSaveNotice != nil },
                set: { if !$0 { imageGroupSaveNotice = nil } }
            )
        ) {
            Button(AppLanguage.text("知道了"), role: .cancel) { imageGroupSaveNotice = nil }
        } message: {
            Text(imageGroupSaveNotice ?? "")
        })
        let composerView = AnyView(composerStage1
        .sheet(item: $filePreview) { selection in
            FileDownloadPanel(key: selection.key, store: store, workspace: native)
        }
        .sheet(isPresented: $chooseMembers) {
            MemberPicker(chat: chat, store: store, workspace: native, chosen: $mentioning, everyone: $mentioningEveryone)
        }
        .sheet(isPresented: $showMultiSearch) {
            ConversationMultiSearchSheet(chat: chat, messages: messages, store: store) { key in
                showMultiSearch = false
                highlightedOrigin = key.serverOrLocalID
                positionTimeline(at: key, in: messages, placement: .center, animated: true)
            }
        }
        .sheet(item: $noteExportTarget) { target in
            if let native {
                CloudNoteEditor(workspace: native, inbox: store, target: target) { draft in
                    try await native.submitFavoriteNote(draft, in: store)
                }
            }
        }
        .sheet(item: $remindTargetMessage) { msg in
            MessageRemindPickerSheet(message: msg, chatID: chat.id, workspace: native, store: store) { notice in
                remindNotice = notice
            }
        }
        .sheet(isPresented: $showQuickReplies) {
            QuickReplyPickerSheet(
                onInsert: { phrase in
                    if composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        composerDraft.text = phrase
                    } else {
                        composerDraft.text += "\n" + phrase
                    }
                    composerFocused = true
                },
                onSendNow: canSend ? { phrase in
                    if let saved = store.enqueueText(phrase, to: chat.id, consuming: .unchanged) {
                        typingController?.onMessageSent(sentText: true)
                        returnToLatest(messages, endingSearch: readingSearchTarget)
                        if let native {
                            Task { await store.submitText(saved, confirmedRecipient: chat.id, using: native) }
                        } else {
                            Task { await store.submitText(saved, confirmedRecipient: chat.id, using: FixtureTextDriver()) }
                        }
                    }
                } : nil
            )
        }
        .sheet(item: $scheduleTargetMessage) { msg in
            ScheduleRemindersCenterSheet(
                workspace: native,
                peer: chat.id,
                initialTitle: String(store.displayBody(msg).prefix(60))
            )
        }
        .alert(AppLanguage.text("提示"), isPresented: Binding(get: { remindNotice != nil }, set: { if !$0 { remindNotice = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { remindNotice = nil }
        } message: {
            Text(remindNotice ?? "")
        })
        return conversationDialogs(for: composerView)
    }

    private func conversationDialogs(for content: AnyView) -> AnyView {
        let firstAlerts = AnyView(content.alert(AppLanguage.text("提醒群内所有人？"),
                            isPresented: $confirmEveryoneSend) {
            Button(AppLanguage.text("发送并提醒所有人")) {
                let intent = pending
                pending = nil
                if let intent, mentionsEveryone(intent) { dispatch(intent) }
            }
            Button(AppLanguage.text("取消"), role: .cancel) { pending = nil }
        } message: {
            Text(AppLanguage.text("chat.send.everyone", defaultValue: "会在「\(store.currentTitle(chat))」提醒全体成员。发送前将重新核验你的群权限。"))
        }
        .alert(AppLanguage.text("未取消发送"), isPresented: Binding(get: { queuedCancellationError != nil },
                                                 set: { if !$0 { queuedCancellationError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { queuedCancellationError = nil }
        } message: {
            if let queuedCancellationError { Text(queuedCancellationError) }
        }
        .alert(AppLanguage.text("撤回这条消息？"), isPresented: $confirmRecall) {
            Button(AppLanguage.text("撤回消息"), role: .destructive) {
                if let prompt = pendingRecall, let native, canSend, !native.syncing, scenePhase == .active {
                    Task {
                        guard canSend, !native.syncing, scenePhase == .active else { return }
                        let result = await store.requestRecall(prompt.target, from: prompt.visibleKey,
                                                              confirmedThread: chat.id, using: native)
                        if result == .notSubmitted && store.displayRecall(prompt.target.key) == nil && canSend {
                            recallNotice = true
                        }
                    }
                } else { recallNotice = true }
                pendingRecall = nil
            }
            Button(AppLanguage.text("取消"), role: .cancel) { pendingRecall = nil }
        } message: {
            Text(AppLanguage.text("chat.recall.scope", defaultValue: "「\(store.currentTitle(chat))」中的消息将尝试撤回。如果超出微信允许的时间，可能无法撤回。"))
        }
        .alert("本机收藏", isPresented: Binding(get: { favoriteNotice != nil }, set: { if !$0 { favoriteNotice = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { favoriteNotice = nil }
        } message: {
            Text(favoriteNotice ?? "")
        }
        .alert("无法另存到微信云端收藏", isPresented: $unavailableCloudFavorite) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text("未提交保存。请确认所选消息仍可读取，且没有其他正在进行的收藏操作。")
        }
        .alert("链接卡片", isPresented: Binding(get: { linkNotice != nil }, set: { if !$0 { linkNotice = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { linkNotice = nil }
        } message: {
            Text(linkNotice ?? "")
        })
        return AnyView(firstAlerts
        .alert(AppLanguage.text("未能提交撤回"), isPresented: $recallNotice) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text(AppLanguage.text("请刷新会话，确认所选消息仍可撤回。"))
        }
        .alert("无法保存表情发送状态", isPresented: $stickerError) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text("请先检查会话记录，不要重复发送。")
        }
        .alert("语音发送", isPresented: Binding(get: { voiceStatus != nil }, set: { if !$0 { voiceStatus = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { voiceStatus = nil }
        } message: {
            Text(voiceStatus ?? "")
        }
        .alert("附件草稿", isPresented: Binding(get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
        .alert("视频", isPresented: Binding(get: { videoError != nil }, set: { if !$0 { videoError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { videoError = nil }
        } message: {
            Text(videoError ?? "")
        }
        .alert(AppLanguage.text("文件"), isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { fileError = nil }
        } message: {
            Text(fileError ?? "")
        }
        .alert("图片", isPresented: Binding(get: { pictureError != nil }, set: { if !$0 { pictureError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { pictureError = nil }
        } message: {
            Text(pictureError ?? "")
        }
        .alert(AppLanguage.text("无法保存消息"), isPresented: $invalid) {
            Button(AppLanguage.text("好"), role: .cancel) {}
        } message: {
            Text(AppLanguage.text("请检查本机存储和引用状态，或缩短消息后重试。"))
        })
    }

    private func systemNoticeRow(_ message: ChatMessage, highlighted: Bool) -> some View {
        let isPat = message.patNotice != nil || message.systemNoticeType == 10_002 || message.systemNoticeType == 62
        let isPaymentNotice = message.body.hasPrefix("🧧 ")
        let displayText = message.patNotice.map { store.resolvedPatText($0, in: chat.id) } ?? message.body
        let involvesSelf = message.patNotice.map {
            $0.fromUser == store.snapshot.account || $0.pattedUser == store.snapshot.account
        } ?? false
        return VStack(spacing: 4) {
            Text(verbatim: WeChatEmojiDisplay.bundled.render(displayText))
                .font(.footnote.weight(isPat && involvesSelf ? .medium : .regular))
                .foregroundStyle(isPat && involvesSelf ? Color.primary.opacity(0.75) : Color.secondary)
                .multilineTextAlignment(.center)
            if !isPat && !isPaymentNotice {
                messageTimestamp(message.date)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isPat ? 4 : 7)
        .background(highlighted ? Color.teal.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity)
        .contextMenu {
            if let native, canSend, store.canRecallPat(message.key),
               let pat = message.patNotice,
               let clientID = pat.clientMessageId,
               let localID = pat.localId, localID != 0 {
                Button(role: .destructive) {
                    composerFocused = false
                    let created = UInt32(max(1, Int(message.timestamp)))
                    Task { @MainActor in
                        let outcome = await native.recallPat(
                            chatID: chat.id,
                            serverID: message.id,
                            clientMessageID: clientID,
                            localID: localID,
                            createdAt: created
                        )
                        if outcome == .accepted {
                            store.removeRecalledPat(message.key)
                        }
                    }
                } label: {
                    Label(AppLanguage.text("撤回"), systemImage: "arrow.uturn.backward")
                }
            }
        }
    }

    private func messageTimestamp(_ date: Date) -> some View {
        Text(verbatim: ConversationTimestamp.format(date, in: timeZone))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private func messageActions(_ message: ChatMessage) -> some View {
        if let native, message.threadID == chat.id, native.favoriteContent(for: message, in: store) != nil {
            Button {
                guard scenePhase == .active, canView, message.threadID == chat.id else { return }
                do {
                    favoriteNotice = try native.saveLocalFavorite(message.key, in: store)
                        ? AppLanguage.text("已加入本机收藏") : AppLanguage.text("这条消息已在本机收藏中")
                } catch {
                    favoriteNotice = AppLanguage.text("未能加入本机收藏，请确认原消息仍可读取。")
                }
            } label: {
                Label(AppLanguage.text("添加到本机收藏"), systemImage: "bookmark")
            }
        }
        if message.attachedImage != nil && message.attachedImage?.variants.isEmpty == false {
            Button {
                openGallery(message.key)
            } label: {
                Label(AppLanguage.text("查看图片"), systemImage: "photo")
            }
        } else if message.attachedVideo != nil && message.attachedVideo?.copies.isEmpty == false {
            Button {
                openGallery(message.key)
            } label: {
                Label(AppLanguage.text("播放视频"), systemImage: "play.rectangle")
            }
        }
        if message.attachedVoice != nil {
            if translationStore.voiceTranscripts[message.key] != nil {
                Button {
                    translationStore.clearVoice(message.key)
                } label: {
                    Label(AppLanguage.text("收起转文字"), systemImage: "chevron.up")
                }
            }
            Button {
                Task {
                    await translationStore.transcribeVoice(message: message, store: store, workspace: native, localWavURL: nil)
                }
            } label: {
                Label(AppLanguage.text("转文字"), systemImage: "waveform.and.magnifyingglass")
            }
        } else if message.attachedImage == nil && message.attachedVideo == nil &&
                  message.attachedFile == nil && message.attachedSticker == nil &&
                  message.attachedLink == nil && !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if translationStore.textTranslations[message.key] != nil {
                Button {
                    translationStore.clearTranslation(message.key)
                } label: {
                    Label(AppLanguage.text("收起翻译"), systemImage: "chevron.up")
                }
            }
            Button {
                Task {
                    await translationStore.translateText(message: message, workspace: native)
                }
            } label: {
                Label(AppLanguage.text("翻译"), systemImage: "character.bubble")
            }
        }
        if chat.group, let native {
            Button {
                Task {
                    let res = await native.callMobileFeature("chatroom_top_msg", params: [
                        "room": chat.id,
                        "pin": true,
                        "new_msg_id": UInt64(message.id) ?? 0,
                        "msg_type": 1,
                        "summary": String(message.body.prefix(80)),
                        "sender": message.outgoing ? native.account : (message.groupSenderID ?? store.verifiedSender(message)?.id ?? native.account),
                        "create_time": UInt32(max(0, message.timestamp)),
                        "msg_str_id": message.id,
                    ])
                    switch res {
                    case .success:
                        pinnedTopNotice = AppLanguage.text("已将该消息设为群置顶")
                        await reloadPinnedTopMessages()
                    case .failure(let err):
                        pinnedTopNotice = err.message
                    }
                }
            } label: {
                Label(AppLanguage.text("群置顶"), systemImage: "pin")
            }
        }
        if let native, message.threadID == chat.id, cloudFavoriteScope != nil,
           native.cloudFavoriteCopy(for: message, in: store) != nil {
            Button { reviewCloudFavorite(message) } label: {
                Label("另存到微信云端收藏", systemImage: "bookmark.circle")
            }
            .disabled(native.cloudFavoritesWriting)
        }
        if canView, message.threadID == chat.id {
            Button {
                composerFocused = false
                remindTargetMessage = message
            } label: {
                Label(AppLanguage.text("稍后提醒"), systemImage: "bell.badge")
            }
            Button {
                composerFocused = false
                scheduleTargetMessage = message
            } label: {
                Label(AppLanguage.text("提醒/日程"), systemImage: "calendar.badge.plus")
            }
            if let native, native.phase == .connected,
               !store.displayBody(message).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    let body = store.displayBody(message)
                    Task {
                        switch await native.callMobileFeature("light_tool_action", params: [
                            "op": "lang_detect",
                            "text": body,
                        ]) {
                        case .success(let reply):
                            let lang = reply.lightTool?.detectedLang ?? AppLanguage.text("未知")
                            remindNotice = "\(AppLanguage.text("识别语种"))：\(lang)"
                        case .failure(let err):
                            remindNotice = err.message
                        }
                    }
                } label: {
                    Label(AppLanguage.text("识别语种"), systemImage: "globe.badge.chevron.backward")
                }
            }
            Button {
                composerFocused = false
                multiSelectedKeys = [message.key]
                multiSelecting = true
            } label: {
                Label(AppLanguage.text("多选"), systemImage: "checkmark.circle")
            }
        }
        if let native, canView, store.forwardCandidateLabel(message) != nil {
            Button {
                guard scenePhase == .active, canView, let scope = native.interactiveSendScope(store: store),
                      message.threadID == chat.id else { return }
                let window = messages.filter { $0.threadID == chat.id && store.forwardCandidateLabel($0) != nil }
                plainForwardSelection = .init(id: message.key, scope: scope, candidates: window.map(\.key))
            } label: { Label("转发消息", systemImage: "arrowshape.turn.up.right") }
            .disabled(native.interactiveSendScope(store: store) == nil)
        }
        if let card = message.attachedLink, card.kind == .music {
            Button {
                inspectingMusicTarget = InspectingMusicTarget(card: card)
            } label: {
                Label("查看原始内容", systemImage: "doc.text.magnifyingglass")
            }
            Button {
                let raw = card.music?.formattedRawContent(card: card) ?? card.headline
                ChatClipboard.copy(raw)
                UIAccessibility.post(notification: .announcement, argument: "已复制音乐卡片原始内容")
            } label: {
                Label("复制原始内容", systemImage: "doc.on.doc")
            }
            if let dataURL = card.music?.dataURL ?? card.music?.lowDataURL {
                Button {
                    ChatClipboard.copy(dataURL)
                    UIAccessibility.post(notification: .announcement, argument: "已复制音频直链")
                } label: {
                    Label("复制音频直链", systemImage: "waveform")
                }
            }
            if let coverURL = card.music?.coverURL {
                Button {
                    ChatClipboard.copy(coverURL)
                    UIAccessibility.post(notification: .announcement, argument: "已复制封面链接")
                } label: {
                    Label("复制封面链接", systemImage: "photo")
                }
            }
            if let webURL = card.url {
                Button {
                    ChatClipboard.copy(webURL)
                    UIAccessibility.post(notification: .announcement, argument: "已复制网页链接")
                } label: {
                    Label("复制网页链接", systemImage: "link")
                }
            }
        }
        if store.copyableChatText(message) != nil {
            Button {
                guard scenePhase == .active, canView, message.threadID == chat.id,
                      let source = store.currentCopyableChatText(for: message.key) else { return }
                ChatClipboard.copy(source)
                UIAccessibility.post(notification: .announcement, argument: AppLanguage.text("已复制原文"))
            } label: {
                Label(AppLanguage.text("复制原文"), systemImage: "document.on.document")
            }
        }
        if canSend, store.quoteOriginal(message.key, cachedOnly: true) != nil {
            Button {
                guard canView, store.quoteOriginal(message.key) != nil else { return }
                quoting = message.key
                quotingPartialText = nil
                composerFocused = true
            } label: {
                Label(AppLanguage.text("引用回复"), systemImage: "quote.bubble")
            }
            if let source = store.copyableChatText(message), source.count > 1 {
                Button {
                    guard canView, store.quoteOriginal(message.key) != nil else { return }
                    composerFocused = false
                    partialQuoteSheetMessage = message
                } label: {
                    Label(AppLanguage.text("引用部分文字"), systemImage: "selection.pin.in.out")
                }
            }
        }
        if native != nil, canSend, let targetUserID = patTargetID(for: message) {
            Button {
                triggerPat(targetUserID: targetUserID, animateKey: message.key)
            } label: {
                Label(AppLanguage.text("拍一拍"), systemImage: "hand.tap")
            }
        }
        if native != nil, canSend, let target = store.recallTarget(message.key, cachedOnly: true) {
            Button(role: .destructive) {
                composerFocused = false
                pendingRecall = .init(visibleKey: message.key, target: target)
                confirmRecall = true
            } label: {
                Label(AppLanguage.text("撤回消息"), systemImage: "arrow.uturn.backward")
            }
        }
        if canView, message.threadID == chat.id {
            Button {
                composerFocused = false
                batchExportTarget = BatchExportTarget(initialSelected: message.key)
            } label: {
                Label(AppLanguage.text("批量导出"), systemImage: "square.and.arrow.up.on.square")
            }
        }
    }

    private func recalledConversationBubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.outgoing { Spacer(minLength: 40) }
            VStack(alignment: message.outgoing ? .trailing : .leading, spacing: 4) {
                VStack(alignment: .leading, spacing: 6) {
                    if let member = store.verifiedSender(message) {
                        Text(member.displayName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if message != message.redacted() {
                        if message.attachedImage != nil || message.attachedSticker != nil ||
                            message.attachedVoice != nil || message.attachedVideo != nil || message.attachedFile != nil {
                            RecalledAttachmentRow(message: message, store: store, workspace: native)
                        } else {
                            let content = message.attachedLink?.title ?? message.attachedContact?.headline ??
                                message.attachedLocation?.headline ?? message.attachedForward?.title ??
                                store.displayBody(message)
                            Text(verbatim: WeChatEmojiDisplay.bundled.render(content)).textSelection(.enabled)
                        }
                    }
                    HStack(spacing: 10) {
                        Label("消息已撤回", systemImage: "arrow.uturn.backward")
                            .font(.caption).foregroundStyle(.secondary)
                        if let reeditText = recalledReeditText(for: message) {
                            Button(AppLanguage.text("重新编辑")) {
                                if composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    composerDraft.text = reeditText
                                } else {
                                    composerDraft.text += "\n" + reeditText
                                }
                                composerFocused = true
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(AppPalette.bubble(outgoing: message.outgoing), in: RoundedRectangle(cornerRadius: 17))
                messageTimestamp(message.date)
            }
            if !message.outgoing, message.applicationMessage?.weRunRankCard == nil { Spacer(minLength: 40) }
        }
    }

    private func patTargetID(for message: ChatMessage) -> String? {
        if message.outgoing {
            return store.snapshot.account
        }
        if chat.group {
            return message.groupSenderID ?? store.verifiedSender(message)?.id
        }
        return chat.id
    }

    private func bubbleAvatarChat(for message: ChatMessage) -> Chat? {
        guard let targetID = patTargetID(for: message) else { return nil }
        if let existing = store.chatSummary(for: targetID) {
            return existing
        }
        let title = message.outgoing ? "我" : (store.verifiedSender(message)?.displayName ?? chat.title)
        return Chat(id: targetID, title: title, symbol: "person.fill", tint: chat.tint, group: false)
    }

    private var multiSelectToolBar: some View {
        let count = multiSelectedKeys.count
        return HStack(spacing: 10) {
            Text(AppLanguage.text("已选 \(count) 项"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if let native, let scope = native.interactiveSendScope(store: store) {
                        Button {
                            let candidates = messages.filter {
                                $0.threadID == chat.id && multiSelectedKeys.contains($0.key) && store.forwardCandidateLabel($0) != nil
                            }
                            guard let first = candidates.first else { return }
                            multiSelecting = false
                            multiSelectedKeys.removeAll()
                            plainForwardSelection = .init(id: first.key, scope: scope, candidates: candidates.map(\.key))
                        } label: {
                            Label(AppLanguage.text("转发"), systemImage: "arrowshape.turn.up.right")
                                .font(.subheadline)
                        }
                        .disabled(count == 0 || !messages.contains { multiSelectedKeys.contains($0.key) && store.forwardCandidateLabel($0) != nil })
                    }
                    Button {
                        copyMultiSelectedText()
                    } label: {
                        Label(AppLanguage.text("复制"), systemImage: "doc.on.doc")
                            .font(.subheadline)
                    }
                    .disabled(count == 0)
                    Button {
                        let selected = multiSelectedKeys
                        let first = messages.first(where: { selected.contains($0.key) })?.key
                        multiSelecting = false
                        multiSelectedKeys.removeAll()
                        batchExportTarget = BatchExportTarget(
                            initialSelected: selected.count <= 1 ? first : nil,
                            preselectedKeys: selected
                        )
                    } label: {
                        Label(AppLanguage.text("导出"), systemImage: "square.and.arrow.up")
                            .font(.subheadline)
                    }
                    .disabled(count == 0)
                    if let native, native.phase == .connected, native.displayedFavoritesInbox === store {
                        Button {
                            saveMultiSelectedAsCloudNote(workspace: native)
                        } label: {
                            Label(AppLanguage.text("存为笔记"), systemImage: "note.text.badge.plus")
                                .font(.subheadline)
                        }
                        .disabled(count == 0)
                    }
                    if let native, native.phase == .connected {
                        let outgoingServerIds = messages.compactMap { msg -> UInt64? in
                            let sidStr = msg.overwriteNewMsgId ?? msg.id
                            guard msg.threadID == chat.id, multiSelectedKeys.contains(msg.key),
                                  msg.outgoing, TextDelivery.validServerID(sidStr),
                                  let sid = UInt64(sidStr) else { return nil }
                            return sid
                        }
                        if !outgoingServerIds.isEmpty {
                            Button {
                                multiSelecting = false
                                multiSelectedKeys.removeAll()
                                Task {
                                    switch await native.callMobileFeature("msg_remind_action", params: [
                                        "op": "batch_revoke",
                                        "chat_name": chat.id,
                                        "msg_ids": outgoingServerIds,
                                    ]) {
                                    case .success(let reply):
                                        let n = reply.msgRemind?.revokedCount ?? UInt32(outgoingServerIds.count)
                                        remindNotice = AppLanguage.text("已提交批量撤回（\(n) 条）")
                                    case .failure(let err):
                                        remindNotice = err.message
                                    }
                                }
                            } label: {
                                Label(AppLanguage.text("撤回"), systemImage: "arrow.uturn.backward")
                                    .font(.subheadline)
                            }
                        }
                    }
                }
            }
            Button(AppLanguage.text("取消")) {
                multiSelecting = false
                multiSelectedKeys.removeAll()
            }
            .font(.subheadline.weight(.medium))
        }
        .frame(minHeight: 44)
    }

    private func toggleMultiSelection(_ key: MessageKey) {
        if multiSelectedKeys.contains(key) {
            multiSelectedKeys.remove(key)
        } else if multiSelectedKeys.count < 100 {
            multiSelectedKeys.insert(key)
        }
    }

    private func resolvedMultiSelectSender(for message: ChatMessage) -> String {
        if message.outgoing { return AppLanguage.text("我") }
        if let verified = store.verifiedSender(message)?.displayName, !verified.isEmpty {
            return verified
        }
        if let senderID = message.groupSenderID, !senderID.isEmpty {
            if let contact = store.snapshot.directory?.contacts[senderID] {
                if let remark = contact.remark?.trimmingCharacters(in: .whitespacesAndNewlines), !remark.isEmpty {
                    return remark
                }
                if !contact.displayName.isEmpty && contact.displayName != senderID {
                    return contact.displayName
                }
                if let nick = contact.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
                    return nick
                }
            }
            if let member = store.roster(for: chat.id)?.members.first(where: { $0.id == senderID }),
               !member.displayName.isEmpty {
                return member.displayName
            }
            return senderID
        }
        return store.currentTitle(chat)
    }

    private func saveMultiSelectedAsCloudNote(workspace: NativeWorkspace) {
        let selected = messages.filter {
            $0.threadID == chat.id && multiSelectedKeys.contains($0.key) && !store.isRecalled($0.serviceKey)
        }
        guard !selected.isEmpty else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        var entries: [String] = []
        entries.reserveCapacity(selected.count)
        for msg in selected {
            let sender = resolvedMultiSelectSender(for: msg)
            let timeText = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(msg.timestamp)))
            let rawBody = store.currentCopyableChatText(for: msg.key) ?? store.displayBody(msg)
            let body = rawBody.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let safeBody = body.isEmpty ? AppLanguage.text("[消息]") : body
            entries.append("[\(timeText)] \(sender):\n\(safeBody)")
        }

        let header = AppLanguage.text("来自「\(store.currentTitle(chat))」的聊天记录（\(selected.count) 条）")
        var blocks: [CloudNoteBlock] = [CloudNoteBlock(text: header)]
        if entries.count <= 60 {
            blocks.append(contentsOf: entries.map { CloudNoteBlock(text: $0) })
        } else {
            let chunkSize = max(1, (entries.count + 59) / 60)
            var index = 0
            while index < entries.count {
                let end = min(entries.count, index + chunkSize)
                blocks.append(CloudNoteBlock(text: entries[index..<end].joined(separator: "\n\n")))
                index = end
            }
        }

        multiSelecting = false
        multiSelectedKeys.removeAll()
        noteExportTarget = CloudNoteTarget(workspace: workspace, initialBlocks: blocks)
    }

    private func copyMultiSelectedText() {
        let selected = messages.filter { $0.threadID == chat.id && multiSelectedKeys.contains($0.key) }
        var parts: [String] = []
        for msg in selected {
            guard let text = store.currentCopyableChatText(for: msg.key) else { continue }
            let sender = msg.outgoing ? AppLanguage.text("我") : (store.verifiedSender(msg)?.displayName ?? chat.title)
            parts.append("\(sender):\n\(text)")
        }
        if !parts.isEmpty {
            ChatClipboard.copy(parts.joined(separator: "\n\n"))
            UIAccessibility.post(notification: .announcement, argument: AppLanguage.text("已复制选中消息"))
        }
        multiSelecting = false
        multiSelectedKeys.removeAll()
    }

    private func triggerPat(targetUserID: String, animateKey: MessageKey?) {
        guard let native, canSend, scenePhase == .active else { return }
        let now = Date()
        if let last = lastPatAtByTarget[targetUserID], now.timeIntervalSince(last) < 2.0 {
            return
        }
        lastPatAtByTarget[targetUserID] = now
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        if let animateKey {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.35)) {
                patWiggleKey = animateKey
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if patWiggleKey == animateKey { patWiggleKey = nil }
            }
        }
        Task { @MainActor in
            if let reply = try? await native.sendPat(chatID: chat.id, targetUserID: targetUserID) {
                if reply.serviceCode == 0 {
                    store.appendLocalPatNotice(
                        chatID: chat.id,
                        targetUserID: targetUserID,
                        patSuffix: reply.patSuffix,
                        serverMessageID: reply.serverMessageId,
                        clientMessageID: reply.clientMessageId,
                        localID: reply.localId,
                        createdAt: reply.createdAt
                    )
                }
                await native.refresh()
            }
        }
    }

    private func isStandaloneCard(_ message: ChatMessage) -> Bool {
        if message.callHistory != nil || message.isUnsupportedApplicationMessage { return false }
        if let ref = store.sentMediaReference(for: message, cachedOnly: true) {
            return ref.kind == .picture || ref.kind == .video || ref.kind == .sticker
        }
        if message.attachedImage != nil && message.attachedImage?.variants.isEmpty == false {
            return true
        }
        if message.attachedVideo != nil && !message.isLocal && message.attachedVideo?.copies.isEmpty == false {
            return true
        }
        if message.attachedSticker != nil && !message.isLocal && message.attachedSticker?.hasRenderableSource == true {
            return true
        }
        if message.applicationMessage?.paymentCard != nil { return true }
        if message.applicationMessage?.weRunRankCard != nil { return true }
        if let app = message.applicationMessage, !app.placeholder, app.subtype == 2000 || app.subtype == 2001 {
            return true
        }
        if message.attachedLink?.kind == .music {
            return true
        }
        return message.attachedContact != nil || message.attachedForward != nil
    }

    private func conversationBubble(_ message: ChatMessage, history: [ChatMessage],
                                    searchAnchor: MessageKey?) -> some View {
        let senderAvatar = bubbleAvatarChat(for: message)
        let patTarget = patTargetID(for: message)
        let standalone = isStandaloneCard(message) &&
            store.preview(for: message, cachedOnly: true) == nil &&
            !store.mentionsThisAccount(message)
        return HStack(alignment: .top, spacing: 8) {
            if message.outgoing { Spacer(minLength: 40) }
            if !message.outgoing, message.applicationMessage?.weRunRankCard == nil, let avatarChat = senderAvatar {
                Avatar(
                    chat: avatarChat,
                    size: 34,
                    store: store,
                    workspace: native,
                    room: chat.group ? chat.id : nil
                )
                .offset(x: patWiggleKey == message.key ? 5 : 0)
                .contentShape(Rectangle())
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { value in
                    guard canView, scenePhase == .active else { return }
                    switch value {
                    case .first:
                        if let patTarget { triggerPat(targetUserID: patTarget, animateKey: message.key) }
                    case .second:
                        avatarProfile = store.profileForIncomingAvatar(message, in: chat)
                    }
                })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: avatarChat.title))
                .accessibilityAction(named: Text("查看联系人资料")) {
                    if canView, scenePhase == .active { avatarProfile = store.profileForIncomingAvatar(message, in: chat) }
                }
            }
            VStack(alignment: message.outgoing ? .trailing : .leading, spacing: 4) {
                if standalone, let member = store.verifiedSender(message) {
                    Text(member.displayName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 7) {
                    if let preview = store.preview(for: message, cachedOnly: true) {
                        QuotedContext(preview: preview) { id in
                            highlightedOrigin = id
                            let key = MessageKey(threadID: chat.id, serverOrLocalID: id)
                            if store.usesIndexedHistory || store.searchAnchor(key, in: chat.id, history: history) != nil {
                                positionTimeline(at: key, in: history, placement: .center, animated: true)
                            }
                        }
                    }
                    if native != nil, canView, message.embeddedQuote?.mediaBytes ?? 0 > 0,
                       let excerpt = store.quotedMedia(for: message.key, cachedOnly: true) {
                        let image = excerpt.image != nil
                        Button {
                            guard scenePhase == .active, canView,
                                  store.quotedMedia(for: message.key, cachedOnly: true) == excerpt else { return }
                            quoteMediaPreview = .init(key: message.key, image: image)
                        } label: {
                            Label(image ? "查看引用图片" : "查看引用表情",
                                  systemImage: image ? "photo" : "face.smiling")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    if canView, message.embeddedQuote?.link != nil, let link = store.quotedWebLink(for: message.key, cachedOnly: true) {
                        Button { showWebLink(link) } label: {
                            Label("核对引用链接", systemImage: "link")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    if !standalone, let member = store.verifiedSender(message) {
                        Text(member.displayName).font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if store.mentionsThisAccount(message) {
                        Label("提到了我", systemImage: "at")
                            .font(.caption.bold())
                            .foregroundStyle(.teal)
                    }
                    if let ref = store.sentMediaReference(for: message, cachedOnly: true) {
                        SentMediaInline(reference: ref, store: store, allowed: canView) {
                            guard canView, scenePhase == .active, store.permitsSentMedia(ref),
                                  (ref.kind != .voice && ref.kind != .video || native?.voiceDisplay == nil) else { return }
                            sentMediaPreview = ref
                        } fallback: {
                            messageContent(message)
                        }
                    } else {
                        messageContent(message)
                    }
                }
                .contextMenu { messageActions(message) }
                .padding(.horizontal, standalone ? 0 : 14)
                .padding(.vertical, standalone ? 0 : 10)
                .background(
                    standalone ? Color.clear : AppPalette.bubble(outgoing: message.outgoing),
                    in: RoundedRectangle(cornerRadius: standalone ? 8 : 17, style: .continuous)
                )
                .overlay {
                    if !standalone {
                        RoundedRectangle(cornerRadius: 17)
                            .strokeBorder(.primary.opacity(0.07), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if highlightedOrigin == message.id || searchAnchor == message.key {
                        RoundedRectangle(cornerRadius: standalone ? 8 : 17, style: .continuous)
                            .strokeBorder(Color.teal.opacity(0.7), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                if let sec = store.securityNotice(for: message.serviceKey), sec.hasWarning {
                    HStack(spacing: 6) {
                        Label(
                            sec.isRiskFile
                                ? AppLanguage.text("微信安全提醒：该文件存在风险")
                                : AppLanguage.text("微信安全提醒：请注意消息风险"),
                            systemImage: "exclamationmark.shield.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        if let rawUrl = sec.riskWarningUrl,
                           let url = URL(string: rawUrl),
                           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                            Button(AppLanguage.text("查看说明")) {
                                openCardURL(rawUrl, for: message, reader: false)
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if let state = translationStore.voiceTranscripts[message.key] ?? translationStore.textTranslations[message.key] {
                    let isVoiceBanner = translationStore.voiceTranscripts[message.key] != nil
                    InlineTranslationBanner(
                        state: state,
                        isVoice: isVoiceBanner,
                        onRetranslate: {
                            Task {
                                if isVoiceBanner {
                                    await translationStore.transcribeVoice(message: message, store: store, workspace: native, localWavURL: nil, forceRefresh: true)
                                } else {
                                    await translationStore.translateText(message: message, workspace: native, forceRefresh: true)
                                }
                            }
                        },
                        onDismiss: {
                            translationStore.clearVoice(message.key)
                            translationStore.clearTranslation(message.key)
                        }
                    )
                }
                if !message.outgoing, !message.isLocal, !store.isRecalled(message.serviceKey),
                   let native, message.attachedFile != nil || message.attachedImage != nil ||
                    message.attachedVideo != nil || message.attachedVoice != nil || message.attachedSticker != nil {
                    AutomaticMediaActivitySection(key: message.key, workspace: native, store: store)
                }
                if let phase = store.displayRecall(message.serviceKey) {
                    Label(phase.title, systemImage: phase == .submitting ? "clock" : "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(phase == .needsReview ? Color.orange : Color.secondary)
                        .accessibilityHint(phase == .needsReview ? "下拉刷新同步结果；不会自动重试" : "")
                } else if !store.isRecalled(message.serviceKey), let phase = store.displayPhase(message) {
                    if phase == .queued {
                        VStack(alignment: .trailing, spacing: 2) {
                            Button { prepare(.queued(message.key)) } label: {
                                Label(native == nil ? "提交本机演示" : AppLanguage.text("发送"), systemImage: "arrow.up.circle")
                                    .font(.footnote)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canSend)
                            Button(role: .destructive) {
                                cancelQueuedSend(message.key)
                            } label: {
                                Label(AppLanguage.text("取消发送"), systemImage: "xmark.circle")
                                    .font(.footnote)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.borderless)
                            .disabled(scenePhase != .active)
                        }
                    } else {
                        Label(phase.title, systemImage: phase.symbol)
                            .font(.caption)
                            .foregroundStyle(phase == .needsReview ? Color.orange : Color.secondary)
                    }
                }
                messageTimestamp(message.date)
            }
            .font(.body)
            if message.outgoing, let avatarChat = senderAvatar {
                Avatar(
                    chat: avatarChat,
                    size: 34,
                    store: store,
                    workspace: native,
                    room: chat.group ? chat.id : nil
                )
                .offset(x: patWiggleKey == message.key ? -5 : 0)
                .onTapGesture(count: 2) {
                    if let patTarget {
                        triggerPat(targetUserID: patTarget, animateKey: message.key)
                    }
                }
            }
            if !message.outgoing, message.applicationMessage?.weRunRankCard == nil { Spacer(minLength: 40) }
        }
    }

    @ViewBuilder
    private func messageContent(_ message: ChatMessage) -> some View {
        if message.isUnsupportedApplicationMessage {
            Label(AppLanguage.text("暂不支持的消息"), systemImage: "questionmark.bubble")
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(12)
                .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        } else if let record = message.callHistory {
            callHistoryBubble(record, outgoing: message.outgoing)
        } else if let werunCard = message.applicationMessage?.weRunRankCard {
            Button {
                showWeRunFromBiz = true
            } label: {
                WeRunRankCardBubbleView(
                    card: werunCard,
                    messageTimestamp: message.timestamp,
                    store: store,
                    workspace: native
                )
            }
            .buttonStyle(.plain)
        } else if let paymentCard = message.applicationMessage?.paymentCard {
            let paymentState = store.effectivePaymentState(for: message)
            Button {
                paymentSelection = PaymentSelection(message: message, card: paymentCard)
            } label: {
                PaymentCardBubbleView(
                    message: message,
                    card: paymentCard,
                    state: paymentState
                )
            }
            .buttonStyle(.plain)
        } else if let app = message.applicationMessage, !app.placeholder, app.subtype == 2000 || app.subtype == 2001 {
            let paymentState = store.effectivePaymentState(for: message)
            let fallbackKind = app.subtype == 2000 ? "transfer" : (app.paymentRole != nil ? "groupAA" : "redPacket")
            let fallbackCard = PaymentCardProjection(
                kind: fallbackKind,
                amountText: nil,
                title: nil,
                subtitle: nil,
                initialStatus: paymentState?.status ?? 1,
                beginTime: nil,
                invalidTime: nil,
                groupAARole: app.paymentRole,
                payerCount: nil,
                protectedPacket: app.expansionPacket
            )
            Button {
                paymentSelection = PaymentSelection(message: message, card: fallbackCard)
            } label: {
                PaymentCardBubbleView(
                    message: message,
                    card: fallbackCard,
                    state: paymentState
                )
            }
            .buttonStyle(.plain)
        } else if let contact = message.attachedContact {
            let canOfferAdd = native != nil && contact.canAddFriend != false &&
                contact.username != store.snapshot.account &&
                !store.hasDirectChat(id: contact.username) &&
                contact.protectedPacket != nil
            MessageCardTile(contact: contact, onAddFriend: canOfferAdd ? {
                if let packet = contact.protectedPacket {
                    cardFriendTarget = .init(card: contact, peer: chat.id, messageID: message.id, packet: packet)
                }
            } : nil)
        } else if let pin = message.attachedLocation {
            MessageCardTile(location: pin) {
                scenePhase == .active && canView &&
                    store.staticLocation(for: message.key) == pin
            }
        } else if let groupNote = message.attachedGroupNote {
            GroupNoteBubbleView(
                note: groupNote,
                store: store,
                canJoin: native != nil && canSend && chat.group
            ) {
                groupNoteEditorTarget = GroupNoteEditorTarget(existingNote: groupNote)
            }
        } else if let record = message.attachedForward {
            Button { forwardedSelection = .init(id: message.key) } label: {
                ForwardedCardView(record: record)
            }
            .buttonStyle(.plain)
        } else if let due = message.dueReminder {
            VStack(alignment: .leading, spacing: 6) {
                Label(AppLanguage.text("消息提醒"), systemImage: "bell.badge.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(due.text ?? due.title ?? message.body)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                if let t = due.scheduledTime, !t.isEmpty {
                    Label(t, systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !due.threadID.isEmpty, !due.serverID.isEmpty {
                    Button {
                        let targetKey = MessageKey(threadID: due.threadID, serverOrLocalID: due.serverID)
                        let targetChat = due.threadID == chat.id
                            ? chat
                            : (store.chats.first(where: { $0.id == due.threadID }) ?? Chat(
                                id: due.threadID,
                                title: due.threadID,
                                symbol: due.threadID.hasSuffix("@chatroom") ? "person.2.fill" : "person.fill",
                                tint: 0,
                                group: due.threadID.hasSuffix("@chatroom")
                            ))
                        dueReminderDestination = DueReminderDestination(chat: targetChat, target: targetKey)
                    } label: {
                        Label(AppLanguage.text("查看原消息"), systemImage: "arrow.uturn.forward.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                }
            }
            .frame(maxWidth: 240, alignment: .leading)
        } else if let card = message.attachedLink {
            if card.kind == .music {
                let link = store.webLink(in: message)
                MusicCardView(card: card, interactive: canView, onOpenLink: {
                    if let link { showWebLink(link) }
                })
            } else if native != nil, canView, store.channelsCard(for: message.key, cachedOnly: true) != nil {
                Button {
                    openGallery(message.key)
                } label: {
                    ChannelsLinkCardView(card: card, key: message.key, store: store, workspace: native, showAction: true, usesLiveLookup: false)
                }
                .buttonStyle(.plain)
                .accessibilityHint("打开播放页面，不会自动下载")
            } else if card.kind == .channels {
                ChannelsLinkCardView(card: card, key: message.key, store: store, workspace: native, usesLiveLookup: false)
            } else if card.kind == .notice,
                      card.templateCard?.isMeaningful == true || !(card.readerArticles ?? []).isEmpty {
                LinkCardView(
                    card: card,
                    showAction: canView,
                    onOpenURL: { rawURL, reader in
                        openCardURL(rawURL, for: message, reader: reader)
                    },
                    onOpenMiniProgram: { appID, username, pagePath in
                        openCardMiniProgram(appID: appID, username: username, pagePath: pagePath, title: card.title)
                    },
                    onOpenTingPlaylist: { categoryID, title in
                        openCardTingPlaylist(categoryID: categoryID, title: title ?? card.title)
                    }
                )
            } else if let link = store.webLink(in: message) {
                VStack(alignment: .leading, spacing: 6) {
                    Button { showWebLink(link) } label: { LinkCardView(card: card, showAction: true) }
                        .buttonStyle(.plain)
                        .accessibilityHint("打开原网页")
                    if WeChatWebViewer.supportsReader(link.address) {
                        Button { showWebLink(link, reader: true) } label: {
                            Label("阅读文章", systemImage: "book.pages").font(.subheadline)
                                .frame(minHeight: 36)
                        }.buttonStyle(.borderless)
                    }
                }
            } else {
                LinkCardView(card: card)
            }
        } else if let sticker = message.attachedSticker {
            if !message.isLocal, sticker.hasRenderableSource {
                Button {
                    guard scenePhase == .active, canView, store.sticker(for: message.key) == sticker else { return }
                    stickerPreview = .init(key: message.key)
                } label: {
                    InlineStickerBubble(key: message.key, sticker: sticker, store: store, workspace: native, scrollState: scrollState)
                }
                .buttonStyle(.plain)
                .accessibilityHint(AppLanguage.text("轻点查看"))
            } else {
                let issue: StickerDownloadIssue = sticker.hasBlockedAddress == true ? .addressNotApproved : .noSource
                VStack(alignment: .leading, spacing: 2) {
                    StickerCard(note: message.isLocal ? nil : issue.title)
                    if !message.isLocal, canView {
                        DownloadLogButton(diagnostic: .init(.sticker, .prepare, .init(sticker: issue)))
                    }
                }
            }
        } else if let voice = message.attachedVoice {
            if !message.isLocal && voice.protectedPacket != nil {
                InlineVoiceBubbleSlot(key: message.key, voice: voice, workspace: native) {
                    playingVoice = .init(key: message.key)
                }
            } else {
                VoiceCard(voice: voice, note: message.isLocal ? nil : AppLanguage.text("暂不可播放"))
            }
        } else if let video = message.attachedVideo {
            if !message.isLocal && !video.copies.isEmpty {
                InlineVideoBubbleSlot(key: message.key, video: video, store: store, workspace: native) {
                    openGallery(message.key)
                }
            } else {
                VideoCard(video: video, note: message.isLocal ? nil : AppLanguage.text("暂不可播放"), enabled: false)
            }
        } else if let miniLaunch = message.resolvedMiniProgramLaunch(
            chatPeerId: chat.id,
            isGroup: chat.group,
            accountUsername: native?.account,
            accountDisplayName: native?.accountDisplayName
        ) {
            MiniProgramChatCardView(
                message: message,
                launch: miniLaunch,
                workspace: native
            ) {
                miniProgramToOpen = miniLaunch
            }
        } else if let richCard = message.applicationMessage?.richCard {
            RichAppCardView(
                card: richCard,
                interactive: canView,
                onOpenURL: { rawURL in
                    openCardURL(rawURL, for: message, reader: false)
                },
                onOpenMiniProgram: { appID, username, pagePath in
                    openCardMiniProgram(appID: appID, username: username, pagePath: pagePath, title: richCard.title)
                },
                onOpenTingPlaylist: { categoryID, title in
                    openCardTingPlaylist(categoryID: categoryID, title: title ?? richCard.title)
                }
            )
        } else if let file = message.attachedFile {
            if file.uploading == true {
                AttachmentCard(file: file, status: AppLanguage.text("上传中…"), action: nil)
            } else if !message.isLocal && file.protectedPacket != nil {
                InlineFileBubbleSlot(key: message.key, file: file, workspace: native) {
                    if store.isRiskFileBlocked(message.serviceKey) {
                        riskFileConfirmTarget = message.key
                    } else {
                        filePreview = .init(key: message.key)
                    }
                }
            } else {
                AttachmentCard(file: file, status: message.isLocal ? nil : AppLanguage.text("暂不支持下载"), action: nil)
            }
        } else if let attached = message.attachedImage {
            if attached.variants.isEmpty {
                Label("图片暂不可预览", systemImage: "photo")
                    .foregroundStyle(.secondary)
            } else {
                InlinePictureBubbleSlot(key: message.key, attached: attached, store: store, workspace: native, scrollState: scrollState) {
                    openGallery(message.key)
                }
            }
        } else if message.localPicture == true && message.body == "图片" {
            Label("图片", systemImage: "photo")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 28)
        } else if let link = store.webLink(in: message) {
            Button { showWebLink(link) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Label {
                        Text(verbatim: link.host).font(.subheadline.weight(.semibold))
                            .lineLimit(2).truncationMode(.middle)
                    } icon: { Image(systemName: "link") }
                    Text(verbatim: link.address.absoluteString)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                .frame(minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityHint("先查看实际地址，再选择是否打开")
        } else {
            let source = store.displayBody(message)
            if careModeTapToSpeak {
                let isSpeaking = careModeSpeech.speakingKey == message.key
                VStack(alignment: .leading, spacing: 4) {
                    RichMessageContentView(source: source, outgoing: message.outgoing) { url in
                        showWebLink(ChatWebLink(id: message.key, source: .plain(url.absoluteString), address: url))
                    }
                    HStack(spacing: 4) {
                        Image(systemName: isSpeaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                        Text(isSpeaking ? AppLanguage.text("正在朗读，轻点停止") : AppLanguage.text("轻点朗读"))
                    }
                    .font(.caption2)
                    .foregroundStyle(isSpeaking ? Color.orange : Color.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    careModeSpeech.toggleSpeak(source, key: message.key)
                }
            } else {
                RichMessageContentView(source: source, outgoing: message.outgoing) { url in
                    showWebLink(ChatWebLink(id: message.key, source: .plain(url.absoluteString), address: url))
                }
            }
        }
    }

    private func callHistoryBubble(_ record: CallHistorySummary, outgoing: Bool) -> some View {
        CallHistoryBubbleView(
            record: record,
            outgoing: outgoing,
            chat: chat,
            store: store,
            native: native
        )
    }

    private func isGroupableMedia(_ message: ChatMessage) -> Bool {
        guard !store.isRecalled(message.serviceKey),
              !message.isSystemNotice,
              message.callHistory == nil,
              message.quoteServerID == nil,
              message.embeddedQuote == nil
        else { return false }
        if message.attachedImage != nil || message.localPicture == true || message.attachedVideo != nil {
            return true
        }
        guard let kind = store.sentMediaReference(for: message, cachedOnly: true)?.kind else { return false }
        return kind == .picture || kind == .video
    }

    private func canMergeMedia(_ current: ChatMessage, into group: [ChatMessage]) -> Bool {
        guard let first = group.first,
              current.outgoing == first.outgoing,
              current.groupSenderID == first.groupSenderID,
              let gid = first.imageGroupID, !gid.isEmpty,
              let curGid = current.imageGroupID, !curGid.isEmpty
        else { return false }
        return gid == curGid
    }

    private func isSupersededTransferReceipt(_ message: ChatMessage, earlierKeys: Set<String>) -> Bool {
        guard let app = message.applicationMessage, !app.placeholder, app.subtype == 2000,
              let key = app.paymentKey, earlierKeys.contains(key) else {
            return false
        }
        if let initial = app.paymentCard?.initialStatus, [2, 3, 4, 5].contains(initial) {
            return true
        }
        return message.body.contains("已收款") || message.body.contains("已拒收") ||
               message.body.contains("已过期") || message.body.contains("已退还")
    }

    private func groupedTimelineItems(rows: [ChatMessage], startIndex: Int) -> [TimelineDisplayItem] {
        let calendar = Calendar.current
        var earlierTransferKeys = Set<String>()
        for i in 0..<min(startIndex, rows.count) {
            if let app = rows[i].applicationMessage, !app.placeholder, app.subtype == 2000,
               let key = app.paymentKey {
                earlierTransferKeys.insert(key)
            }
        }
        var result: [TimelineDisplayItem] = []
        var idx = startIndex
        while idx < rows.count {
            let msg = rows[idx]
            if isSupersededTransferReceipt(msg, earlierKeys: earlierTransferKeys) {
                idx += 1
                continue
            }
            if let app = msg.applicationMessage, !app.placeholder, app.subtype == 2000,
               let key = app.paymentKey {
                earlierTransferKeys.insert(key)
            }
            let firstDateHeader = idx == 0 || !calendar.isDate(msg.date, inSameDayAs: rows[idx - 1].date)
            if isGroupableMedia(msg), let explicitGroupID = msg.imageGroupID, !explicitGroupID.isEmpty {
                var group = [msg]
                var next = idx + 1
                while next < rows.count, isGroupableMedia(rows[next]),
                      canMergeMedia(rows[next], into: group) {
                    group.append(rows[next])
                    next += 1
                }
                if group.count >= 2 {
                    if !expandedImageGroupIDs.contains(explicitGroupID) {
                        result.append(.imageGroup(firstIndex: idx, groupID: explicitGroupID, messages: group, showDateHeader: firstDateHeader))
                    } else {
                        let displayCount = max(group.count, group.compactMap(\.imageGroupCount).max() ?? group.count)
                        result.append(.imageGroupCollapse(groupID: explicitGroupID, count: displayCount, outgoing: msg.outgoing))
                        for offset in group.indices {
                            let curIdx = idx + offset
                            let showHeader = curIdx == 0 || !calendar.isDate(group[offset].date, inSameDayAs: rows[curIdx - 1].date)
                            result.append(.single(index: curIdx, message: group[offset], showDateHeader: showHeader))
                        }
                    }
                } else {
                    result.append(.single(index: idx, message: msg, showDateHeader: firstDateHeader))
                }
                idx = next
            } else {
                result.append(.single(index: idx, message: msg, showDateHeader: firstDateHeader))
                idx += 1
            }
        }
        return result
    }

    @ViewBuilder
    private func imageGroupRow(groupID: String, messages: [ChatMessage], searchAnchor: MessageKey?) -> some View {
        let first = messages[0]
        let anchorIndex = searchAnchor.flatMap { anchor in messages.firstIndex(where: { $0.key == anchor }) }
        let avatarChat = bubbleAvatarChat(for: first)
        let patTarget = patTargetID(for: first)
        let highlighted = anchorIndex != nil || (highlightedOrigin.map { origin in messages.contains(where: { $0.id == origin }) } ?? false)
        ImageGroupBubble(
            groupID: groupID,
            messages: messages,
            initialIndex: anchorIndex ?? 0,
            highlighted: highlighted,
            saving: savingImageGroupID == groupID,
            senderName: store.verifiedSender(first)?.displayName,
            avatarChat: avatarChat,
            roomID: chat.group ? chat.id : nil,
            store: store,
            workspace: native,
            canView: canView,
            canSend: canSend,
            onOpenMessage: { target in
                if target.attachedImage != nil || target.attachedVideo != nil {
                    openGallery(target.key)
                } else if let ref = store.sentMediaReference(for: target, cachedOnly: true),
                          canView, scenePhase == .active, store.permitsSentMedia(ref) {
                    sentMediaPreview = ref
                }
            },
            onSaveTargets: { targets in
                Task { await saveImageGroup(targets, groupID: groupID) }
            },
            onExpand: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    _ = expandedImageGroupIDs.insert(groupID)
                }
            },
            onQuote: { target in
                guard canSend, !target.isLocal else { return }
                quoting = target.key
                quotingPartialText = nil
                composerFocused = true
            },
            onTapAvatar: {
                guard canView, scenePhase == .active else { return }
                avatarProfile = store.profileForIncomingAvatar(first, in: chat)
            },
            onPat: patTarget.map { target in
                { triggerPat(targetUserID: target, animateKey: first.key) }
            }
        )
    }

    @MainActor
    private func saveImageGroup(_ targets: [ChatMessage], groupID: String) async {
        guard savingImageGroupID == nil, canView, scenePhase == .active, !targets.isEmpty else { return }
        guard await BatchPhotosExporter.ensureAddPermission() else {
            imageGroupSaveNotice = AppLanguage.text("请先在系统「设置」中允许将照片添加到相册。")
            return
        }
        savingImageGroupID = groupID
        defer { savingImageGroupID = nil }
        var sources: [PhotosMediaSource] = []
        var unresolved = 0
        for msg in targets {
            guard !Task.isCancelled, canView, scenePhase == .active else { break }
            if let original = native?.cachedOriginal(msg.key),
               let source = PhotosMediaSource(picture: original) {
                sources.append(source)
                continue
            }
            if let ref = store.sentMediaReference(for: msg, cachedOnly: true), ref.kind == .picture,
               let bytes = await AccountMediaCache.shared.load(ref.slot(), format: "picture", maximum: OutgoingPicture.maxBytes),
               let source = try? PhotosMediaSource.displayStill(fromData: bytes) {
                sources.append(source)
                continue
            }
            if let still = native?.cachedConversationPicture(msg.key, in: store, cachedOnly: true)?.images.first,
               let source = try? PhotosMediaSource.displayStill(still) {
                sources.append(source)
                continue
            }
            if let native, let attached = msg.attachedImage {
                var resolved: PhotosMediaSource?
                for variant: PictureVariant in [.standard, .thumbnail] where attached.variants.contains(variant) {
                    if let presentation = try? await native.previewPicture(msg.key, using: variant),
                       let still = presentation.images.first,
                       let source = try? PhotosMediaSource.displayStill(still) {
                        resolved = source
                        break
                    }
                }
                if let resolved {
                    sources.append(resolved)
                    continue
                }
            }
            unresolved += 1
        }
        let outcome = await BatchPhotosExporter.saveAll(sources) { canView && scenePhase == .active }
        if outcome.permissionDenied {
            imageGroupSaveNotice = AppLanguage.text("请先在系统「设置」中允许将照片添加到相册。")
            return
        }
        let totalFailed = unresolved + outcome.failed
        if totalFailed == 0 {
            imageGroupSaveNotice = AppLanguage.text("已保存 \(outcome.saved) 张图片到相册。")
        } else if outcome.saved > 0 {
            imageGroupSaveNotice = AppLanguage.text("已保存 \(outcome.saved)/\(targets.count) 张图片到相册，\(totalFailed) 张暂无法获取。")
        } else {
            imageGroupSaveNotice = AppLanguage.text("当前图片尚未下载完成或已失效，暂无法保存到相册。")
        }
    }

    private func showWebLink(_ link: ChatWebLink, reader: Bool = false) {
        guard canView, scenePhase == .active, link.id.threadID == chat.id,
              store.isCurrentWebLink(link) else { return }
        composerFocused = false
        opensArticleReader = reader && WeChatWebViewer.supportsReader(link.address)
        linkToOpen = link
    }

    private func openCardURL(_ rawURL: String, for message: ChatMessage, reader: Bool = false) {
        guard let resolved = LinkCard.webAddress(rawURL) else { return }
        showWebLink(
            ChatWebLink(id: message.key, source: .plain(resolved.absoluteString), address: resolved),
            reader: reader
        )
    }

    private func openCardMiniProgram(appID: String?, username: String?, pagePath: String?, title: String?) {
        guard canView, scenePhase == .active else { return }
        composerFocused = false
        miniProgramToOpen = MiniProgramLaunchInfo(
            appId: appID ?? "",
            username: username,
            pagePath: pagePath,
            scene: chat.group ? MiniProgramScene.groupChatCard.rawValue : MiniProgramScene.singleChatCard.rawValue,
            title: title,
            chatPeerId: chat.id,
            accountUsername: native?.account,
            accountDisplayName: native?.accountDisplayName
        )
    }

    private func openCardTingPlaylist(categoryID: String, title: String?) {
        guard canView, scenePhase == .active, !categoryID.isEmpty else { return }
        composerFocused = false
        tingCategoryToOpen = TingCardPayload(
            cardId: categoryID,
            categoryId: categoryID,
            listenId: nil,
            title: title ?? "听一听",
            subTitle: "",
            coverUrl: nil,
            cardType: 2,
            itemCount: 0,
            isLiked: false,
            previewTracks: []
        )
    }


    private func clearFileSelection() {
        fileRequest = UUID()
        fileTask?.cancel()
        fileTask = nil
        importingFile = false
        filePreview = nil
    }

    private func readFiles(_ urls: [URL], mode: ConversationFileImport.Mode) {
        _ = beginAttachmentImport(count: urls.count, mode: mode) { allowDisk in
            { try await ConversationFileImport.read(urls, mode: mode, allowDisk: allowDisk) }
        }
    }

    private func importProviders(_ providers: [NSItemProvider]) -> Bool {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable else { return false }
        return beginAttachmentImport(count: providers.count, mode: .automatic) { allowDisk in
            let batch = try ProviderAttachmentBatch(providers, allowDisk: allowDisk)
            return { try await batch.read() }
        }
    }

    private func beginAttachmentImport(
        count: Int, mode: ConversationFileImport.Mode,
        start: (Bool) throws -> (@Sendable () async throws -> [StagedConversationAttachment])
    ) -> Bool {
        guard canSend, !importingFile, !importingVideo, !openingPhoto, scenePhase != .background,
              count > 0, attachmentReview == nil, store.attachmentBatchProgress == nil, attachmentSendTask == nil else { return false }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(count) else { return false }
        let allowDisk = native != nil
        let work: @Sendable () async throws -> [StagedConversationAttachment]
        do { work = try start(allowDisk) }
        catch {
            fileError = "未找到可导入的附件。请尝试从「文件」选取。"
            return false
        }
        importingFile = true
        fileError = nil
        let request = UUID()
        fileRequest = request
        fileTask = Task {
            let selected = Task.detached(priority: .userInitiated, operation: work)
            defer {
                if fileRequest == request { importingFile = false; fileTask = nil }
            }
            do {
                let items = try await withTaskCancellationHandler {
                    try await selected.value
                } onCancel: { selected.cancel() }
                guard !Task.isCancelled, fileRequest == request, attachmentPickIsCurrent(scope) else { return }
                appendStagedAttachments(items)
            } catch {
                guard !Task.isCancelled, fileRequest == request, attachmentPickIsCurrent(scope) else { return }
                if case ConversationFileImport.Issue.item(let number, let kind) = error {
                    let guidance: String
                    switch kind {
                    case .picture:
                        guidance = mode == .originalMedia
                            ? AppLanguage.text("请选择 25 MiB 以内的静态图片。JPEG 和 PNG 最长边为 32,768 像素，超限时可按原文件添加。")
                            : "请选择 50 MiB 以内的 JPEG、PNG、HEIC、HEIF、GIF 或 WebP，也可改按原文件添加。"
                    case .video: guidance = "需要两分钟以内、可压缩的本地视频，也可改按原文件添加。"
                    case .file: guidance = allowDisk
                        ? "每批最多 512 MiB，准备后的内存附件共用 64 MiB。"
                        : "离线演示的普通文件每个最多 16 MiB。"
                    }
                    fileError = "无法准备所选第 \(number) 项（\(kind.label)）。" + guidance + " 原草稿未修改。"
                } else {
                    fileError = "请检查所选文件，勿重复选择同一文件。未提交任何附件。"
                }
            }
        }
        return true
    }

    private func attachmentPickIsCurrent(_ scope: UUID?) -> Bool {
        guard canSend, scenePhase != .background else { return false }
        if let native { return scope != nil && native.attachmentStagingScope(in: store, recipient: chat.id) == scope }
        return true
    }

    private func fitsCurrentDraft(_ count: Int) -> Bool {
        let existing = store.attachmentDraft(in: chat.id)?.items.count ?? 0
        guard count <= ConversationAttachmentDraft.limit - existing else {
            attachmentError = "每个会话最多 10 项附件；原草稿未修改。"
            return false
        }
        return true
    }

    private func appendStagedAttachments(_ items: [StagedConversationAttachment]) {
        guard canSend else { return }
        if store.stageAttachments(items, in: chat.id) { composerFocused = false }
        else {
            attachmentError = "无法加入附件草稿。每个会话最多 10 项；所有草稿共用 64 MiB 内存和 512 MiB 暂存上限。原草稿未修改。"
        }
    }

    private func openAttachmentReview(_ media: ConversationAttachmentDraft) {
        guard scenePhase == .active, canSend, attachmentReview == nil, attachmentSendTask == nil,
              !openingPhoto, !importingVideo, !importingFile else { return }
        reviewedComposerText = composerDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : composerDraftInput
        composerFocused = false
        attachmentReview = media
    }

    private func permitsCombinedText(_ text: ConversationComposerDraft) -> Bool {
        restoredComposerDraft && !composerDraft.conflict && composerDraftInput == text &&
            text.valid(for: chat.id) &&
            (text.quote.map { store.quoteOriginal($0) != nil } ?? true) &&
            store.permitsMentions(text.mentions, in: chat.id, everyone: text.mentionEveryone)
    }

    private var remoteTypingTitle: String? {
        guard !chat.group, canView, let mode = native?.remoteTypingMode(for: chat.id) else {
            return nil
        }
        switch mode {
        case .typing: return AppLanguage.text("对方正在输入…")
        case .recording: return AppLanguage.text("对方正在讲话…")
        }
    }

    private func recalledReeditText(for message: ChatMessage) -> String? {
        guard message.outgoing, canSend, restoredComposerDraft, message != message.redacted(),
              message.attachedImage == nil, message.attachedSticker == nil,
              message.attachedVoice == nil, message.attachedVideo == nil,
              message.attachedFile == nil, message.attachedLink == nil,
              message.attachedContact == nil, message.attachedLocation == nil,
              message.attachedForward == nil else {
            return nil
        }
        let body = store.displayBody(message)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return body
    }

    private func handleBizMenuTap(_ button: BizMenuButtonPayload) {
        let lowerVal = button.value.lowercased()
        let lowerNative = (button.nativeUrl ?? "").lowercased()
        let lowerEcsNative = (button.ecsNativeUri ?? "").lowercased()
        if lowerNative.contains("rankmyhomepage")
            || lowerVal.contains("rankmyhomepage")
            || lowerEcsNative.contains("rankmyhomepage") {
            showMyWeRunHome = true
            return
        }
        if lowerNative.contains("devicerankview")
            || lowerEcsNative.contains("devicerankview")
            || (chat.id == "gh_43f2581f6fd6" && (
                button.name.contains("排行") ||
                button.name.contains("步数") ||
                lowerVal.contains("rank") ||
                lowerNative.contains("rank")
            )) {
            showWeRunFromBiz = true
            return
        }
        if let launch = button.resolvedMiniProgramLaunch(
            bizUsername: chat.id,
            accountUsername: store.snapshot.account,
            accountDisplayName: native?.accountDisplayName
        ) {
            miniProgramToOpen = launch
            return
        }
        if let url = button.resolvedFallbackWebURL {
            bizOpenURL = url
            return
        }
        if button.buttonType == 5 {
            bizActionNotice = AppLanguage.text("未能从菜单配置解析到小程序信息（\(button.name)）。")
            return
        }
        guard let native, native.phase == .connected else {
            bizActionNotice = AppLanguage.text("连接微信账号后可触发公众号菜单命令。")
            return
        }
        Task {
            let res = await native.callMobileFeature("biz_menu_click", params: [
                "biz_username": chat.id,
                "button_id": button.id,
                "key": button.key,
                "click_type": 1,
            ])
            switch res {
            case .success:
                await native.refresh()
            case .failure(let err):
                bizActionNotice = err.message
            }
        }
    }

    private func syncTypingContext() {
        if typingController == nil {
            typingController = TypingIndicatorController { [weak native] threadID, active, mode in
                native?.sendTypingIndicator(threadID: threadID, active: active, mode: mode)
            }
        }
        typingController?.updateContext(
            threadID: chat.id,
            ownUsername: native?.account,
            enabled: native != nil && canSend && scenePhase == .active && native?.phase == .connected
        )
    }

    private func sendAttachmentsFromComposer(_ media: ConversationAttachmentDraft, text: ConversationComposerDraft?) {
        guard attachmentReview == nil else { return }
        if media.containsOriginalMedia || text?.mentionEveryone == true {
            openAttachmentReview(media)
        } else {
            beginAttachmentSend(media, order: media.items.map(\.id), text: text)
        }
    }

    private func performSendContactCard(_ target: Chat) {
        pendingContactCardTarget = nil
        guard !sendingContactCard, let native, canSend, scenePhase == .active,
              let lease = native.connectedInboxLease(store: store) else { return }
        sendingContactCard = true
        Task { @MainActor in
            defer { sendingContactCard = false }
            do {
                _ = try await native.sendContactCard(to: chat.id, contactUsername: target.id, store: store, lease: lease)
                // Read the account-bound timeline; a receipt is not a saved message.
                if scenePhase == .active, canView, store.usesIndexedHistory { updateHistory() }
            } catch ContactCardSendIssue.rejected {
                linkNotice = "服务端未接受这张名片。"
            } catch {
                linkNotice = "名片发送未确认，请先查看聊天记录，不要重复发送。"
            }
        }
    }

    private func performSendVoiceRecording(_ recording: VoiceRecording) {
        guard recordingVoice, canSend, scenePhase == .active, voiceSendTask == nil else { return }
        let activeQuote = quoting
        let activePartial = quotingPartialText
        typingController?.onMessageSent(sentText: false)
        recordingVoice = false
        voiceSendTask = Task {
            defer { voiceSendTask = nil }
            let driver: any VoiceSubmissionDriver
            if let native { driver = native } else { driver = FixtureTextDriver() }
            let result = await store.sendVoiceRecording(recording, to: chat.id,
                                                        confirmedRecipient: chat.id,
                                                        quoting: activeQuote, quotePartialText: activePartial,
                                                        using: driver)
            if canView { returnToLatest(messages, endingSearch: readingSearchTarget) }
            switch result {
            case .complete:
                if let activeQuote, quoting == activeQuote {
                    quoting = nil
                    quotingPartialText = nil
                }
            case .notStarted:
                voiceStatus = "这次录音没有开始发送，请检查会话或连接状态。"
            case .stopped(let confirmed, let total, let uncertain):
                let summary = "已确认 \(confirmed)/\(total) 段。"
                let detail = uncertain
                    ? "有一段结果待确认，后续已停止。请先检查会话，不要重发整段录音。"
                    : "发送已停止，未处理的语音段不会自动重发。"
                voiceStatus = summary + detail
            }
        }
    }

    private func beginAttachmentSend(_ media: ConversationAttachmentDraft, order: [UUID],
                                     text: ConversationComposerDraft?, mergeAsImageGroup: Bool = true) {
        guard store.attachmentDraft(in: chat.id)?.id == media.id, attachmentSendTask == nil, canSend, scenePhase == .active,
              !openingPhoto, !importingVideo, !importingFile,
              !order.isEmpty, store.attachmentBatchProgress == nil else { return }
        let scope = native?.attachmentBatchScope(in: store, recipient: chat.id)
        guard native == nil || scope != nil else { return }
        if let text, !permitsCombinedText(text) {
            attachmentError = "文字、引用或提及已变化，请重新核对。"
            return
        }
        let mediaGroupCount = media.items.filter { item in
            guard order.contains(item.id) else { return false }
            switch item {
            case .picture, .video: return true
            case .file: return false
            }
        }.count
        let groupID = (mergeAsImageGroup && mediaGroupCount >= 2) ? UUID().uuidString.lowercased() : nil
        let groupCount: Int? = groupID != nil ? mediaGroupCount : nil
        let reviewed = text.map { AttachmentBatchText(input: $0, composerRevision: composerDraft.revision) }
        let mediaQuote = reviewed == nil ? quoting : nil
        let mediaQuotePartial = mediaQuote != nil ? quotingPartialText : nil
        attachmentReview = nil
        typingController?.onMessageSent(sentText: text != nil)
        attachmentSendTask = Task {
            defer { attachmentSendTask = nil }
            if let text, !permitsCombinedText(text) {
                attachmentError = "文字、引用或提及已变化，请重新核对。"
                return
            }
            let driver: any PictureSubmissionDriver & VideoSubmissionDriver & FileSubmissionDriver & TextSubmissionDriver
            if let native { driver = native } else { driver = FixtureTextDriver() }
            let result = await store.sendAttachmentDraft(in: chat.id, revision: media.id, order: order,
                                                         confirmedRecipient: chat.id, using: driver, diskDriver: native,
                                                         text: reviewed, textDriver: driver, imageGroupID: groupID,
                                                         imageGroupCount: groupCount, mediaQuote: mediaQuote,
                                                         mediaQuotePartialText: mediaQuotePartial,
                                                         didQueueText: {
                clearSubmittedComposer()
            }, didQueueMediaQuote: {
                if let mediaQuote, quoting == mediaQuote {
                    quoting = nil
                    quotingPartialText = nil
                }
            }) {
                guard canSend, scenePhase == .active else { return false }
                if let native { return native.attachmentBatchScope(in: store, recipient: chat.id) == scope }
                return true
            }
            if canView { returnToLatest(messages, endingSearch: readingSearchTarget) }
            attachmentError = attachmentBatchNotice(result, noun: text == nil ? "附件" : "文字与附件", unit: "项")
        }
    }

    private func attachmentBatchNotice(_ result: AttachmentBatchResult, noun: String, unit: String) -> String? {
        switch result {
        case .complete: return nil
        case .notStarted: return "这批\(noun)未提交。请检查会话或连接状态。"
        case .stopped(let confirmed, let total, let reason):
            let summary = "已确认 \(confirmed)/\(total) \(unit)。"
            switch reason {
            case .interrupted: return summary + "其余项目没有继续提交。"
            case .notSubmitted: return summary + "下一项未提交，后续已停止。"
            case .rejected: return summary + "下一项被拒绝，后续已停止。"
            case .needsReview: return summary + "有一项结果待确认，后续已停止。请先检查会话，不要整批重发。"
            }
        }
    }

    private func prepareVideos(_ selection: [PhotosPickerItem], original: Bool) async {
        guard !Task.isCancelled, canSend, videoImportRequest == nil, attachmentSendTask == nil,
              store.attachmentBatchProgress == nil, (1...ReviewedVideoBatch.limit).contains(selection.count),
              !original || native != nil else { return }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(selection.count) else {
            selectedVideos = []
            return
        }
        let request = UUID()
        videoImportRequest = request
        importingVideo = true
        videoError = nil
        func current() -> Bool {
            !Task.isCancelled && videoImportRequest == request && attachmentPickIsCurrent(scope) &&
                selection == selectedVideos && original == pickVideoOriginal
        }
        defer {
            if videoImportRequest == request {
                videoImportRequest = nil
                importingVideo = false
                selectedVideos = []
            }
        }
        var items: [PickedVideo] = []
        for (index, item) in selection.enumerated() {
            guard current() else { return }
            do {
                let picked: PickedVideo?
                if original {
                    picked = try await item.loadTransferable(type: PickedOriginalVideo.self)?.selection
                } else {
                    picked = try await item.loadTransferable(type: PickedVideo.self)
                }
                guard current() else { return }
                guard let picked else { throw VideoChoiceError.unsupported }
                items.append(picked)
                guard ReviewedVideoBatch(items) != nil else {
                    videoError = original
                        ? "原视频合计最多 512 MiB，播放版及封面合计最多 64 MiB。未提交任何视频。"
                        : "播放版及封面合计最多 64 MiB。未提交任何视频。"
                    return
                }
            } catch {
                guard current() else { return }
                let rule = original
                    ? "请选择两分钟以内、可生成播放版的原视频。"
                    : "请选择两分钟以内、压缩后不超过 16 MiB 的视频。"
                videoError = "无法准备第 \(index + 1) 段视频。" + rule + " 未提交任何视频。"
                return
            }
        }
        if current() { appendStagedAttachments(items.map(StagedConversationAttachment.video)) }
    }

    private func preparePhotos(_ selection: [PhotosPickerItem], original: Bool) async {
        guard !Task.isCancelled, canSend, photoImportID == nil, attachmentSendTask == nil,
              store.attachmentBatchProgress == nil, !selection.isEmpty, selection.count <= ReviewedPictureBatch.limit,
              !original || native != nil else { return }
        let scope = native?.attachmentStagingScope(in: store, recipient: chat.id)
        guard attachmentPickIsCurrent(scope), fitsCurrentDraft(selection.count) else {
            if original { selectedOriginalPhotos = [] } else { selectedPhotos = [] }
            return
        }
        let request = UUID()
        photoImportID = request
        openingPhoto = true
        pictureError = nil
        func current() -> Bool {
            !Task.isCancelled && photoImportID == request && attachmentPickIsCurrent(scope) &&
                selection == (original ? selectedOriginalPhotos : selectedPhotos)
        }
        defer {
            if photoImportID == request {
                photoImportID = nil
                openingPhoto = false
                if original { selectedOriginalPhotos = [] }
                else { selectedPhotos = [] }
            }
        }

        var photos: [PickedPhoto] = []
        for (index, item) in selection.enumerated() {
            guard current() else { return }
            do {
                let picked: PickedPhoto?
                if original { picked = try await item.loadTransferable(type: PickedOriginalPhoto.self)?.photo }
                else { picked = try await item.loadTransferable(type: PickedPhoto.self) }
                guard current() else { return }
                guard let picked else { throw PhotoImportError.unsupported }
                photos.append(picked)
            } catch {
                if current() {
                    pictureError = original
                        ? AppLanguage.text("无法准备第 \(index + 1) 张原图。JPEG、PNG 最长边为 32,768 像素，原图须在 25 MiB 以内。也可改用压缩图片。未提交任何照片。")
                        : "无法读取第 \(index + 1) 张。请选择 50 MB 以内的 JPEG、PNG 或 HEIF 静态照片。未提交任何照片。"
                }
                return
            }
        }
        if current() { appendStagedAttachments(photos.map(StagedConversationAttachment.picture)) }
    }

    private func cancelQueuedSend(_ key: MessageKey) {
        guard scenePhase == .active, canView, !confirmEveryoneSend else { return }
        guard let target = store.queuedTextCancellation(key, in: chat.id) else {
            queuedCancellationError = QueuedTextCancellationResult.noLongerQueued.failureMessage
            return
        }
        queuedCancellationError = store.cancelQueuedText(target, confirmedThread: chat.id).failureMessage
    }

    private func prepare(_ intent: PendingSend) {
        guard canSend, scenePhase == .active, !confirmEveryoneSend else { return }
        if mentionsEveryone(intent) {
            composerFocused = false
            pending = intent
            confirmEveryoneSend = true
        } else {
            dispatch(intent)
        }
    }

    private func dispatch(_ intent: PendingSend) {
        guard canSend, scenePhase == .active else { return }
        let key: MessageKey
        switch intent {
        case .compose(let body, let target, let ids, let everyone):
            guard restoredComposerDraft, !composerDraft.conflict, composerDraft.text == body, quoting == target,
                  mentioning == ids, mentioningEveryone == everyone else { invalid = true; return }
            guard let saved = store.enqueueText(body, to: chat.id, quoting: target,
                                                quotePartialText: quotingPartialText,
                                                mentioning: ids,
                                                mentionEveryone: everyone,
                                                consuming: .editor(expectedRevision: composerDraft.revision)) else {
                if store.savedComposerDraft(in: chat.id)?.revision != composerDraft.revision {
                    composerDraft.conflict = true
                } else { invalid = true }
                return
            }
            key = saved
            clearSubmittedComposer()
        case .queued(let saved):
            key = saved
        }
        returnToLatest(messages, endingSearch: readingSearchTarget)
        if let native {
            Task { await store.submitText(key, confirmedRecipient: chat.id, using: native) }
        } else {
            Task { await store.submitText(key, confirmedRecipient: chat.id, using: FixtureTextDriver()) }
        }
    }
    private func clearSubmittedComposer() {
        composerDraft.revision = nil
        composerDraft.notSaved = false
        composerDraft.text = ""
        quoting = nil
        quotingPartialText = nil
        mentioning = []
        mentioningEveryone = false
    }
}

private struct PhotoBatchThumbnail: View {
    let jpeg: Data
    @State private var thumbnail: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.teal.opacity(0.10))
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.teal)
            }
        }
        .frame(height: 116)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
        .task {
            let preview = await Task.detached(priority: .utility) {
                PickedPhoto.reviewThumbnail(jpeg)
            }.value
            if !Task.isCancelled { thumbnail = preview }
        }
    }
}

@MainActor
private struct ConversationMediaGallery: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Binding var entry: ConversationMediaEntry?
    let locate: (MessageKey) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene

    private var authorized: Bool {
        scene != .background && (workspace.map { $0.phase == .connected && $0.inbox === store } ?? true)
    }

    private struct GalleryRequest: Equatable {
        let store: ObjectIdentifier
        let thread: String
        let revision: UUID
        let channels: Bool
        let authorized: Bool
        let retry: UUID
    }
    @State private var galleryRetry = UUID()
    @State private var failedRequest: GalleryRequest?
    private var request: GalleryRequest {
        .init(store: ObjectIdentifier(store), thread: chat.id, revision: store.galleryRevision(in: chat.id),
              channels: workspace != nil, authorized: authorized, retry: galleryRetry)
    }
    @State private var loaded: GalleryRequest?
    @State private var items: [ConversationMediaEntry] = []
    @State private var galleryPrefetchReader = UUID()

    private func permits(_ candidate: ConversationMediaEntry) -> Bool {
        authorized && entry == candidate &&
            store.conversationGalleryEntry(for: candidate.key, in: chat.id, allowChannels: workspace != nil) == candidate
    }

    var body: some View {
        let scope = request
        ZStack {
            Color.black.ignoresSafeArea()
            if let entry, permits(entry), let controls = controls(for: entry, scope: scope) {
                media(entry, controls: controls).id(entry.key)
            } else {
                unavailable
            }
        }
        .preferredColorScheme(.dark)
        .task(id: scope) {
            guard scope.authorized else { items = []; loaded = nil; return }
            let result = try? await store.conversationGallery(in: scope.thread, allowChannels: scope.channels)
            guard !Task.isCancelled, request == scope else { return }
            items = result ?? []
            loaded = result == nil ? nil : scope
            failedRequest = result == nil ? scope : nil
        }
        .task(id: "\(entry?.key.serverOrLocalID ?? "")|\(items.count)|\(loaded == scope)") {
            guard scope.authorized, loaded == scope, let current = entry,
                  let index = items.firstIndex(of: current) else { return }
            workspace?.prefetchGalleryAdjacent(items, around: index, reader: galleryPrefetchReader, in: store)
        }
        .onDisappear {
            workspace?.withdrawVisibleHistoryMedia(reader: galleryPrefetchReader, in: store)
        }
    }

    private func controls(for current: ConversationMediaEntry, scope: GalleryRequest) -> ConversationGalleryControls? {
        // Keep the toolbar inset stable while the index loads. A transient
        // index error must not blank an independently verified single item.
        let index = loaded == scope ? items.firstIndex(of: current) : nil
        guard loaded != scope || index != nil else { return nil }
        return .init(position: index ?? 0, count: index == nil ? 0 : items.count,
                     retry: failedRequest == scope ? { galleryRetry = UUID() } : nil, move: { direction in
            guard let index else { return }
            let target = index + direction.rawValue
            guard scene == .active, request == scope, loaded == scope, permits(current),
                  items.indices.contains(target) else { return }
            let next = items[target]
            guard store.conversationGalleryEntry(for: next.key, in: scope.thread, allowChannels: scope.channels) == next
            else { return }
            entry = next
        }, locate: {
            if scene == .active, permits(current) { locate(current.key) }
        })
    }

    @ViewBuilder
    private func media(_ entry: ConversationMediaEntry, controls: ConversationGalleryControls) -> some View {
        switch entry.kind {
        case .image:
            PicturePreviewPanel(key: entry.key, store: store, workspace: workspace,
                                permits: { permits(entry) }, gallery: controls)
        case .video:
            VideoPlaybackPanel(key: entry.key, store: store, workspace: workspace,
                               permits: { permits(entry) }, gallery: controls)
        case .channels:
            if let workspace {
                ChannelsPlaybackPanel(key: entry.key, store: store, workspace: workspace,
                                      permits: { permits(entry) }, gallery: controls)
            } else { unavailable }
        }
    }

    private var unavailable: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ContentUnavailableView("媒体已不可查看", systemImage: "lock",
                                   description: Text("原消息可能已撤回，或账户已断开。"))
                .foregroundStyle(.white)
            VStack {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                Spacer()
            }
        }
    }
}

private struct ConversationGalleryControls: View {
    let position: Int
    let count: Int
    let retry: (() -> Void)?
    let move: (ConversationMediaEntry.Direction) -> Void
    let locate: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            arrow(.previous, enabled: position > 0, title: "上一项", symbol: "chevron.backward")
            if count > 0 {
                Text("\(position + 1) / \(count)")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLanguage.text("media.item.position", defaultValue: "第 \(position + 1) 项，共 \(count) 项"))
            } else if let retry {
                Button("重试加载图库", action: retry)
            } else {
                Text("…").accessibilityHidden(true)
            }
            arrow(.next, enabled: position + 1 < count, title: "下一项", symbol: "chevron.forward")
            Spacer(minLength: 4)
            Button(action: locate) {
                Image(systemName: "scope").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("定位原消息")
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(.teal)
        .padding(.horizontal, 10)
        .background(.bar)
    }

    private func arrow(_ direction: ConversationMediaEntry.Direction, enabled: Bool,
                       title: LocalizedStringKey, symbol: String) -> some View {
        Button { move(direction) } label: {
            Image(systemName: symbol).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(Text(title))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

private struct WeChatSightPlayIcon: View {
    var isLoading: Bool = false
    var progress: Double? = nil
    var failed: Bool = false

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.45))
                .frame(width: 42, height: 42)
            if failed {
                Circle()
                    .strokeBorder(.white.opacity(0.82), lineWidth: 1.5)
                    .frame(width: 42, height: 42)
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            } else if isLoading {
                Circle()
                    .stroke(.white.opacity(0.28), lineWidth: 2.5)
                    .frame(width: 36, height: 36)
                if let progress, progress > 0 {
                    Circle()
                        .trim(from: 0, to: CGFloat(min(max(progress, 0.04), 1)))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .frame(width: 36, height: 36)
                        .rotationEffect(.degrees(-90))
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
            } else {
                Circle()
                    .strokeBorder(.white.opacity(0.88), lineWidth: 1.5)
                    .frame(width: 42, height: 42)
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: 1.5)
            }
        }
    }
}

private struct InlineMediaPlaceholder: View {
    let title: String
    let symbol: String
    var size: CGSize = ConversationMediaTileSize.defaultPlaceholder
    var isLoading: Bool = false
    var progress: Double? = nil
    var failed: Bool = false
    var onRetry: (() -> Void)? = nil

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(.secondarySystemFill))
            if failed {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    if let onRetry {
                        Button(AppLanguage.text("点击重试"), action: onRetry)
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else {
                        Text(AppLanguage.text("加载失败"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if isLoading {
                VStack(spacing: 8) {
                    if let progress, progress > 0 {
                        ZStack {
                            Circle()
                                .stroke(.secondary.opacity(0.25), lineWidth: 3)
                                .frame(width: 34, height: 34)
                            Circle()
                                .trim(from: 0, to: CGFloat(min(1, progress)))
                                .stroke(Color(red: 0.03, green: 0.76, blue: 0.38), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .frame(width: 34, height: 34)
                                .rotationEffect(.degrees(-90))
                        }
                    } else {
                        ProgressView()
                            .tint(.secondary)
                    }
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
    }
}

@MainActor
private struct SentMediaInline<Fallback: View>: View {
    let reference: SentMediaReference
    let store: DemoStore
    let allowed: Bool
    let open: () -> Void
    @ViewBuilder let fallback: () -> Fallback
    @Environment(\.scenePhase) private var scene
    @State private var content: Content?
    @State private var loaded: LoadID?

    private enum Content {
        case image(PicturePresentation), sticker(StickerFrames), asset
    }
    private struct LoadID: Equatable {
        let reference: SentMediaReference
        let revision: UUID
    }

    private var valid: Bool {
        allowed && store.permitsSentMedia(reference, cachedOnly: true)
    }

    private var request: LoadID? {
        guard scene == .active, valid else { return nil }
        return .init(reference: reference, revision: store.sentMediaRevision)
    }

    var body: some View {
        let currentMatch = valid && loaded?.reference == reference && loaded?.revision == store.sentMediaRevision
        Group {
            if currentMatch, let content {
                Button(action: open) {
                    switch content {
                    case .image(let frame):
                        InlineConversationPicture(picture: frame)
                            .overlay(alignment: .center) {
                                if reference.kind == .video {
                                    WeChatSightPlayIcon(isLoading: false, progress: nil)
                                }
                            }
                    case .sticker(let frames):
                        VisibleAnimatedSticker(frames: frames).frame(width: 104, height: 104)
                    case .asset:
                        Label(reference.kind == .file ? reference.filename : reference.kind.title,
                              systemImage: reference.kind == .voice ? "waveform" :
                                (reference.kind == .video ? "play.rectangle" : "doc"))
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 30)
                    }
                }
                .buttonStyle(.plain)
            } else {
                fallback()
            }
        }
        .task(id: request) {
            if !valid {
                content = nil
                loaded = nil
                return
            }
            guard let request else { return }
            if loaded == request, content != nil { return }
            content = nil
            loaded = nil
            let ref = request.reference
            let cache = AccountMediaCache.shared
            guard await cache.hasCopy(ref.slot(), format: ref.kind.rawValue), !Task.isCancelled else { return }
            let result: Content
            switch ref.kind {
            case .picture, .video:
                let poster = ref.kind == .video
                let data = await cache.load(ref.slot(poster: poster), format: poster ? "jpeg" : "picture",
                                            maximum: OutgoingPicture.maxBytes)
                if let data, let image = await sentPictureThumbnail(data) { result = .image(image) }
                else { result = .asset }
            case .sticker:
                if let frames = await ref.stickerFrames(in: cache) {
                    result = .sticker(frames)
                } else { result = .asset }
            case .file, .voice:
                result = .asset
            }
            guard !Task.isCancelled, self.request == request else { return }
            content = result
            loaded = request
        }
    }
}

private func sentPictureThumbnail(_ data: Data) async -> PicturePresentation? {
    await Task.detached(priority: .utility) {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        return PicturePresentation(images: [thumbnail], ends: [], cycles: nil, limited: true)
    }.value
}

@MainActor
private struct SentMediaPreviewPanel: View {
    let reference: SentMediaReference
    let store: DemoStore
    let allows: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var stage: AttachmentStaging?
    @State private var video: AVPlayer?
    @State private var voice = VoicePlayer()
    @State private var wave: Data?
    @State private var failed = false
    @State private var shareStage: AttachmentStaging?
    @State private var exportStage: AttachmentStaging?

    private struct LoadID: Equatable {
        let ref: SentMediaReference
        let revision: UUID
    }
    private var request: LoadID? {
        guard scene == .active, allows(), store.permitsSentMedia(reference) else { return nil }
        return .init(ref: reference, revision: store.sentMediaRevision)
    }

    var body: some View {
        NavigationStack {
            Group {
                if request == nil || failed {
                    ContentUnavailableView("本机副本不可用", systemImage: "exclamationmark.circle")
                } else if let video {
                    VideoPlayer(player: video)
                } else if let wave {
                    Button {
                        guard request != nil else { return }
                        if voice.playing { voice.pause() }
                        else if voice.duration > 0 { do { try voice.resume() } catch { failed = true } }
                        else { do { try voice.start(wave) } catch { failed = true } }
                    } label: {
                        Label(voice.playing ? "暂停播放" : "播放语音", systemImage: voice.playing ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                } else if let stage {
                    WeChatFilePreviewContent(
                        fileURL: stage.url,
                        fileName: stage.name,
                        byteCount: stage.expectedBytes > 0 ? stage.expectedBytes : nil,
                        onOpenExternal: { shareStage = stage },
                        onSaveToFiles: { exportStage = stage }
                    )
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(stage?.name ?? reference.kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { clear(); dismiss() } }
                if let stage {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { shareStage = stage } label: {
                                Label(AppLanguage.text("用其他应用打开"), systemImage: "square.and.arrow.up")
                            }
                            Button { exportStage = stage } label: {
                                Label(AppLanguage.text("保存到「文件」"), systemImage: "folder")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .sheet(item: $shareStage) { item in
            WeChatActivityShareSheet(items: [item.url])
        }
        .sheet(item: $exportStage) { item in
            VerifiedAttachmentExporter(file: item) { _ in
                exportStage = nil
            }
        }
        .task(id: request) {
            clear()
            failed = false
            guard let request else { return }
            if reference.kind == .voice {
                let data = await AccountMediaCache.shared.load(reference.slot(), format: "voice", maximum: VoiceWave.maxBytes)
                guard !Task.isCancelled, self.request == request else { return }
                if let data, VoiceWave.accepts(data) { wave = data } else { failed = true }
            } else {
                let copy = await reference.staged()
                guard !Task.isCancelled, self.request == request else { return }
                guard let copy else { failed = true; return }
                stage = copy
                if reference.kind == .video {
                    let player = AVPlayer(url: copy.url)
                    player.allowsExternalPlayback = false
                    video = player
                }
            }
        }
        .task(id: voice.playing) {
            while voice.playing && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                if !Task.isCancelled { voice.tick() }
            }
        }
        .onChange(of: request) { _, value in if value == nil { clear() } }
        .onDisappear { clear() }
    }

    private func clear() {
        video?.pause()
        video = nil
        voice.stop()
        wave = nil
        stage = nil
        shareStage = nil
        exportStage = nil
    }
}

/// No live download, resending, quoting or link actions for a recalled row.
private struct RecalledAttachmentRow: View {
    let message: ChatMessage
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Environment(\.scenePhase) private var scene
    @State private var visible = false
    @State private var showing = false
    @State private var preview: NativeWorkspace.RetainedRecallCache?

    private var canOpenCache: Bool {
        workspace != nil && (message.attachedFile != nil || message.attachedVideo != nil || message.attachedVoice != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch preview {
            case .picture(let value): InlineConversationPicture(picture: value)
            case .sticker(let frames): VisibleAnimatedSticker(frames: frames).frame(width: 100, height: 100)
            default: Text(verbatim: message.attachedFile?.name ?? message.body).font(.subheadline)
            }
            if canOpenCache {
                Button("查看本机缓存") { showing = true }
                    .font(.footnote)
            }
        }
        .mediaRowVisibility { visible = $0 }
        .task(id: visible && scene == .active && workspace?.messageInboxForDisplay === store) {
            preview = nil
            guard visible, scene == .active, workspace?.messageInboxForDisplay === store else { return }
            let result = await workspace?.retainedRecallCache(message.key, in: store, previewOnly: true)
            guard !Task.isCancelled, visible, scene == .active else { return }
            preview = result
        }
        .sheet(isPresented: $showing) {
            if let workspace {
                RecalledCachePanel(key: message.key, store: store, workspace: workspace)
            }
        }
    }
}

private struct RecalledCachePanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var result: NativeWorkspace.RetainedRecallCache?
    @State private var loading = true
    @State private var player: AVPlayer?
    @State private var audio: AVAudioPlayer?
    @State private var shareStage: AttachmentStaging?
    @State private var exportStage: AttachmentStaging?

    var body: some View {
        NavigationStack {
            Group {
                if scene != .active || workspace.messageInboxForDisplay !== store {
                    Text("本机缓存暂不可用")
                } else if loading {
                    ProgressView()
                } else {
                    switch result {
                    case .video:
                        if let player { VideoPlayer(player: player) }
                    case .file(let stage):
                        WeChatFilePreviewContent(
                            fileURL: stage.url,
                            fileName: stage.name,
                            byteCount: stage.expectedBytes > 0 ? stage.expectedBytes : nil,
                            onOpenExternal: { shareStage = stage },
                            onSaveToFiles: { exportStage = stage }
                        )
                    case .voice:
                        Button("播放本机语音") {
                            guard scene == .active, workspace.messageInboxForDisplay === store,
                                  workspace.voiceDisplay == nil else { return }
                            audio?.play()
                        }
                    default: ContentUnavailableView("本机没有保留可用副本", systemImage: "tray")
                    }
                }
            }
            .navigationTitle("已撤回 · 本机缓存")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                if case .file(let stage) = result {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { shareStage = stage } label: {
                                Label(AppLanguage.text("用其他应用打开"), systemImage: "square.and.arrow.up")
                            }
                            Button { exportStage = stage } label: {
                                Label(AppLanguage.text("保存到「文件」"), systemImage: "folder")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .sheet(item: $shareStage) { item in
            WeChatActivityShareSheet(items: [item.url])
        }
        .sheet(item: $exportStage) { item in
            VerifiedAttachmentExporter(file: item) { _ in
                exportStage = nil
            }
        }
        .task(id: scene == .active && workspace.messageInboxForDisplay === store) {
            clear()
            guard scene == .active, workspace.messageInboxForDisplay === store else { return }
            loading = true
            let value = await workspace.retainedRecallCache(key, in: store, previewOnly: false)
            guard !Task.isCancelled, scene == .active, workspace.messageInboxForDisplay === store else { return }
            result = value
            if case .video(let movie) = value, movie.ready { player = AVPlayer(playerItem: AVPlayerItem(asset: movie.asset)) }
            if case .voice(let bytes) = value { audio = try? AVAudioPlayer(data: bytes) }
            loading = false
        }
        .onChange(of: workspace.voiceDisplay != nil) { _, calling in
            if calling { audio?.stop(); player?.pause() }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        player?.pause(); player = nil
        audio?.stop(); audio = nil
        result = nil
    }
}

private struct InlineConversationPicture: View {
    let picture: PicturePresentation
    var scrollState: TimelineScrollState? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @State private var started = Date()
    @State private var visible = false

    var body: some View {
        let tile = ConversationMediaTileSize.fitting(width: picture.images[0].width, height: picture.images[0].height)
        if !picture.isAnimated {
            Image(decorative: picture.images[0], scale: 1)
                .resizable().scaledToFit()
                .frame(width: tile.width, height: tile.height)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("图片预览")
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30,
                                    paused: reduceMotion || scene != .active || !visible || scrollState?.isScrolling == true)) { context in
                let elapsed = picture.endTime.map { min($0, context.date.timeIntervalSince(started)) }
                    ?? context.date.timeIntervalSince(started)
                let index = reduceMotion ? 0 : picture.frameIndex(at: elapsed)
                let frame = picture.images[index]
                Image(decorative: frame, scale: 1)
                    .resizable().scaledToFit()
                    .frame(width: tile.width, height: tile.height)
                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
            }
            .mediaRowVisibility { showing in
                visible = showing
                if showing { started = .now }
            }
            .overlay(alignment: .bottomTrailing) {
                Text("GIF")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
            .onDisappear { visible = false }
            .accessibilityLabel("图片预览")
        }
    }
}

private struct VideoCard: View {
    let video: AttachedVideo
    let note: String?
    let enabled: Bool
    var poster: CGImage? = nil
    var reservedSize: CGSize = ConversationMediaTileSize.defaultPlaceholder
    var isLoading: Bool = false
    var progress: Double? = nil
    var cached: Bool = false

    private var sizeLabel: String? {
        guard let bytes = video.copies.first?.byteCount, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        if let poster {
            let tile = ConversationMediaTileSize.fitting(width: poster.width, height: poster.height)
            Image(decorative: poster, scale: 1)
                .resizable().scaledToFit()
                .frame(width: tile.width, height: tile.height)
                .background(.black.opacity(0.92))
                .overlay {
                    WeChatSightPlayIcon(isLoading: isLoading, progress: progress)
                }
                .overlay(alignment: .bottom) {
                    ZStack(alignment: .bottom) {
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.60)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 32)
                        HStack(spacing: 4) {
                            if cached {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.9))
                            } else if let sizeLabel {
                                Text(sizeLabel)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                            Spacer()
                            if let duration = video.durationLabel {
                                Text(duration)
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                    }
                    .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel(["视频", video.durationLabel, note].compactMap { $0 }.joined(separator: "，"))
        } else if enabled {
            InlineMediaPlaceholder(
                title: video.durationLabel.map { "视频 · " + $0 } ?? "视频",
                symbol: "play.fill",
                size: reservedSize,
                isLoading: isLoading,
                progress: progress
            )
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: "play.rectangle.fill")
                .font(.title2)
                .foregroundStyle(.teal)
                .frame(width: 44, height: 44)
                .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("视频").font(.subheadline.weight(.semibold))
                let detail = [video.durationLabel, note].compactMap { $0 }.joined(separator: " · ")
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            if enabled { Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true) }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private final class VideoPlayback {
    private let clip: AnyObject
    let player: AVPlayer

    init(clip: AnyObject, asset: AVURLAsset) {
        self.clip = clip
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.allowsExternalPlayback = false
    }
}

@MainActor
struct ArchiveAttachmentPreview: View {
    let claim: LocalArchiveReader.Preview
    let store: DemoStore
    let workspace: NativeWorkspace?
    let permits: () -> Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if permits() {
            switch claim.kind {
            case .image:
                PicturePreviewPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .file:
                FileDownloadPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .video:
                VideoPlaybackPanel(key: claim.key, store: store, workspace: workspace, enrichMetadata: false, permits: permits)
            case .voice:
                VoicePlaybackPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
            case .sticker:
                StickerPreviewPanel(key: claim.key, store: store, workspace: workspace,
                                    allowsLibraryChanges: false, permits: permits)
            case .channels:
                if let workspace {
                    ChannelsPlaybackPanel(key: claim.key, store: store, workspace: workspace, permits: permits)
                } else { unavailable }
            }
        } else { unavailable }
    }

    private var unavailable: some View {
        NavigationStack {
            ContentUnavailableView("附件已不可预览", systemImage: "lock",
                                   description: Text("原消息可能已撤回，或读取授权已结束。"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
    }
}

@MainActor
private struct VideoPlaybackPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var enrichMetadata = true
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var selected: VideoKind?
    @State private var playback: VideoPlayback?
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var loading = false
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var staging: AttachmentStaging?
    @State private var verified: StagedVideo?
    @State private var exportSelection: StagedVideo?
    @State private var receivedBytes: UInt64 = 0
    @State private var exported = false
    @State private var showChrome = true
    @State private var originalKept: Bool?
    @State private var keepBusy = false
    @State private var saveToast: String?
    @State private var dismissDragY: CGFloat = 0

    private var available: AttachedVideo? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let video = store.video(for: key), !video.copies.isEmpty else { return nil }
        return video
    }

    var body: some View {
        let backdropOpacity = max(0.25, 1.0 - Double(abs(dismissDragY)) / 420.0)
        ZStack {
            Color.black.opacity(backdropOpacity).ignoresSafeArea()
            if let video = available,
               let copy = video.copies.first(where: { $0.kind == selected }) ?? video.copies.first {
                ZStack {
                    if let playback {
                        VideoPlayer(player: playback.player)
                            .ignoresSafeArea()
                    } else if !loading, verified == nil, let workspace,
                              workspace.cachedVideo(key, kind: copy.kind) == nil {
                        ZStack {
                            if let poster = workspace.cachedVideoPoster(key, in: store, cachedOnly: true) {
                                Image(decorative: poster, scale: 1)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            VStack(spacing: 12) {
                                VideoStreamPreview(
                                    workspace: workspace,
                                    source: .message(key, video, copy),
                                    autoStart: true,
                                    poster: workspace.cachedVideoPoster(key, in: store, cachedOnly: true),
                                    permits: { permits() && workspace.inbox === store },
                                    download: { load(copy, from: video) }
                                )
                                .id(copy.kind)
                                if failed, let failureLog { DownloadLogButton(diagnostic: failureLog) }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: dismissDragY)
                        .scaleEffect(max(0.75, 1.0 - abs(dismissDragY) / 700.0))
                        .gesture(DragGesture(minimumDistance: 20)
                            .onChanged { value in
                                let dx = value.translation.width
                                let dy = value.translation.height
                                if abs(dy) > abs(dx) {
                                    dismissDragY = dy
                                }
                            }
                            .onEnded { value in
                                let dx = value.translation.width
                                let dy = value.translation.height
                                if abs(dy) > abs(dx),
                                   abs(dy) > 105 || abs(value.predictedEndTranslation.height) > 220 {
                                    dismiss()
                                    return
                                }
                                if let gallery, abs(dx) > abs(dy),
                                   let direction = ConversationMediaEntry.swipe(
                                    horizontal: Double(dx), vertical: Double(dy)) {
                                    gallery.move(direction)
                                }
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    dismissDragY = 0
                                }
                            })
                    } else {
                        ZStack {
                            if let poster = workspace?.cachedVideoPoster(key, in: store, cachedOnly: true) {
                                Image(decorative: poster, scale: 1)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .opacity(loading ? 0.55 : 0.78)
                            }
                            VStack(spacing: 14) {
                                if loading {
                                    let fraction = copy.byteCount > 0 ? min(1, Double(receivedBytes) / Double(copy.byteCount)) : nil
                                    WeChatSightPlayIcon(isLoading: true, progress: fraction)
                                    Text(receivedBytes < copy.byteCount ? AppLanguage.text("正在下载视频…") : AppLanguage.text("正在校验…"))
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(copy.byteCount), countStyle: .file))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.75))
                                    Button(AppLanguage.text("取消下载"), role: .cancel) { clear() }
                                        .font(.subheadline)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 6)
                                        .background(.white.opacity(0.18), in: Capsule())
                                } else if verified == nil {
                                    let cached = workspace?.cachedVideo(key, kind: copy.kind) != nil
                                    Button { load(copy, from: video) } label: {
                                        VStack(spacing: 10) {
                                            WeChatSightPlayIcon(isLoading: false, progress: nil, failed: failed)
                                            Text(cached ? AppLanguage.text("播放已下载的视频") : (failed ? AppLanguage.text("点击重试下载") : AppLanguage.text("下载视频")))
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    if failed, let failureLog { DownloadLogButton(diagnostic: failureLog) }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: dismissDragY)
                        .scaleEffect(max(0.75, 1.0 - abs(dismissDragY) / 700.0))
                    }

                    if showChrome && abs(dismissDragY) < 12 {
                        VStack {
                            videoTopBar(video: video, currentCopy: copy)
                            Spacer()
                            videoBottomBar(video: video, currentCopy: copy)
                        }
                        .transition(.opacity)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    ContentUnavailableView("视频已不可查看", systemImage: "lock")
                        .foregroundStyle(.white)
                }
                .overlay(alignment: .topLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }
            }

            if let saveToast {
                Text(saveToast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.78), in: Capsule())
                    .transition(.opacity)
                    .zIndex(20)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: key) {
            if permits(), enrichMetadata, workspace == nil || workspace?.inbox === store { store.enrichVideo(for: key) }
        }
        .task(id: CachedVideoDemand(video: available, kind: selected, active: scene == .active)) {
            guard !Task.isCancelled, scene == .active, !loading, playback == nil,
                  let workspace, let video = available,
                  let copy = video.copies.first(where: { $0.kind == selected }) ?? video.copies.first,
                  let ready = await workspace.restoreCachedVideo(key, kind: copy.kind, in: store, permits: permits),
                  !Task.isCancelled, !loading, playback == nil, scene == .active, available == video else { return }
            load(copy, from: video, ready: ready)
        }
        .task(id: verified?.id) {
            guard let movie = verified, let workspace,
                  let copy = available?.copies.first(where: { $0.kind == selected }) ?? available?.copies.first,
                  copy.kind == .original else {
                originalKept = nil
                return
            }
            originalKept = await workspace.isOriginalKept(movie.staging, key: key, kind: .originalVideo, quoted: false, in: store)
        }
        .task(id: staging?.id) {
            guard let target = staging else { return }
            while staging === target, !Task.isCancelled {
                receivedBytes = target.currentBytes
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .sheet(item: $exportSelection) { movie in
            VerifiedAttachmentExporter(file: movie.staging, exportURL: movie.url) { saved in
                if saved, available != nil, verified === movie { exported = true }
                exportSelection = nil
            }
        }
        .onChange(of: available) { _, _ in clear() }
        .onChange(of: scene) { _, next in if next == .background { clear() } }
        .onDisappear { clear() }
    }

    @ViewBuilder
    private func videoTopBar(video: AttachedVideo, currentCopy: VideoCopy) -> some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            Spacer()
            if let gallery, gallery.count > 0 {
                HStack(spacing: 6) {
                    Button { gallery.move(.previous) } label: {
                        Image(systemName: "chevron.backward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .disabled(gallery.position <= 0)
                    .opacity(gallery.position <= 0 ? 0.35 : 1)
                    Text("\(gallery.position + 1) / \(gallery.count)")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                    Button { gallery.move(.next) } label: {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .disabled(gallery.position + 1 >= gallery.count)
                    .opacity(gallery.position + 1 >= gallery.count ? 0.35 : 1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.45), in: Capsule())
            }
            Spacer()
            HStack(spacing: 8) {
                if video.copies.count > 1 {
                    Menu {
                        ForEach(video.copies, id: \.kind) { entry in
                            Button {
                                guard entry.kind != currentCopy.kind else { return }
                                clear()
                                selected = entry.kind
                            } label: {
                                if entry.kind == currentCopy.kind {
                                    Label(entry.kind.title, systemImage: "checkmark")
                                } else {
                                    Text(entry.kind.title)
                                }
                            }
                        }
                    } label: {
                        Text(currentCopy.kind.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.45), in: Capsule())
                    }
                }
                if let gallery {
                    Button { gallery.locate() } label: {
                        Image(systemName: "scope")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("定位原消息")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    @ViewBuilder
    private func videoBottomBar(video: AttachedVideo, currentCopy: VideoCopy) -> some View {
        let sizeText = ByteCountFormatter.string(fromByteCount: Int64(currentCopy.byteCount), countStyle: .file)
        HStack(spacing: 10) {
            if let verified, verified.ready {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.03, green: 0.76, blue: 0.38))
                    Text("\(currentCopy.kind.title) · \(sizeText)")
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.black.opacity(0.5), in: Capsule())
            } else if !loading {
                Button { load(currentCopy, from: video) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle")
                            .font(.subheadline)
                        Text(failed ? AppLanguage.text("重试下载") : AppLanguage.text("下载 \(currentCopy.kind.title) (\(sizeText))"))
                            .font(.caption.monospacedDigit().weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                }
            }
            Spacer()
            if let verified, verified.ready {
                Button {
                    Task { await saveVideoToPhotos(verified, video: video) }
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel(AppLanguage.text("保存到相册"))
            }
            Menu {
                if let verified, verified.ready {
                    Button {
                        if available == video && verified.ready { exportSelection = verified }
                    } label: {
                        Label(exported ? AppLanguage.text("再存一份到「文件」") : AppLanguage.text("保存到「文件」"),
                              systemImage: "folder")
                    }
                    if currentCopy.kind == .original, let workspace, let kept = originalKept {
                        Button {
                            guard !keepBusy else { return }
                            keepBusy = true
                            Task {
                                let saved = await workspace.setOriginalKept(
                                    !kept, staging: verified.staging, url: verified.url,
                                    key: key, kind: .originalVideo, quoted: false, in: store)
                                if !Task.isCancelled {
                                    keepBusy = false
                                    if saved {
                                        originalKept = !kept
                                        showVideoToast(!kept ? AppLanguage.text("已保留在本机") : AppLanguage.text("已取消保留"))
                                    } else {
                                        showVideoToast(AppLanguage.text("更新保留状态失败"))
                                    }
                                }
                            }
                        } label: {
                            Label(kept ? AppLanguage.text("取消保留在本机") : AppLanguage.text("保留原视频在本机"),
                                  systemImage: kept ? "pin.slash" : "pin")
                        }
                    }
                }
                if let gallery {
                    Button { gallery.locate() } label: {
                        Label(AppLanguage.text("定位到聊天位置"), systemImage: "scope")
                    }
                }
                if let failureLog {
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: failureLog.report]], options: [
                            .localOnly: true, .expirationDate: Date().addingTimeInterval(600)
                        ])
                        showVideoToast(AppLanguage.text("已复制诊断日志"))
                    } label: {
                        Label(AppLanguage.text("复制诊断日志"), systemImage: "doc.on.doc")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.5), in: Circle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private func showVideoToast(_ text: String) {
        withAnimation { saveToast = text }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if saveToast == text {
                withAnimation { saveToast = nil }
            }
        }
    }

    private func saveVideoToPhotos(_ movie: StagedVideo, video: AttachedVideo) async {
        guard scene == .active, available == video, movie.ready,
              let source = PhotosMediaSource(video: movie) else { return }
        let outcome = await BatchPhotosExporter.saveAll([source]) {
            scene == .active && available == video && self.verified === movie && exportSelection == nil
        }
        if outcome.saved > 0 {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showVideoToast(AppLanguage.text("视频已保存到相册"))
        } else {
            showVideoToast(outcome.permissionDenied ? AppLanguage.text("请在系统「设置」中允许保存视频") : AppLanguage.text("保存失败，请重试"))
        }
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        playback?.player.pause()
        playback?.player.replaceCurrentItem(with: nil)
        playback = nil
        staging = nil
        verified = nil
        exportSelection = nil
        receivedBytes = 0
        exported = false
        loading = false
        failed = false
        failureLog = nil
        originalKept = nil
    }

    private struct CachedVideoDemand: Equatable {
        let video: AttachedVideo?
        let kind: VideoKind?
        let active: Bool
    }

    private func load(_ copy: VideoCopy, from video: AttachedVideo, ready: StagedVideo? = nil) {
        guard !loading, available == video else { return }
        let cached = ready ?? workspace?.cachedVideo(key, kind: copy.kind)
        let target = cached == nil ? (try? copy.makeStaging(allowStandardRepresentation: workspace != nil)) : nil
        guard cached != nil || target != nil else {
            failed = true
            failureLog = .init(.video(copy.kind), .storage, .storage)
            return
        }
        let request = UUID()
        token = request
        loading = true
        failed = false
        failureLog = nil
        staging = target
        receivedBytes = 0
        pending = Task {
            defer {
                if token == request { loading = false; pending = nil; staging = nil }
            }
            do {
                let movie: StagedVideo
                if let cached, cached.ready {
                    movie = cached
                } else if let target {
                    if let workspace {
                        let receipt = try await workspace.downloadVideo(key, copy: copy.kind, into: target, permits: permits)
                        movie = try StagedVideo(staging: target, kind: copy.kind, receipt: receipt)
                    } else {
                        try target.writeDemo(store.demoVideo(for: key, copy: copy.kind))
                        movie = try StagedVideo(staging: target, kind: copy.kind, format: .mp4)
                    }
                } else {
                    failed = true
                    failureLog = .init(.video(copy.kind), .prepare, .unavailable)
                    return
                }
                guard !Task.isCancelled, token == request, available == video else { return }
                verified = movie
                let asset = movie.asset
                guard (try? await asset.load(.isPlayable)) == true,
                      let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
                      !Task.isCancelled, token == request, available == video else {
                    if !Task.isCancelled, token == request, available == video {
                        failed = true
                        failureLog = .init(.video(copy.kind), .decode, .unsupported)
                    }
                    return
                }
                let created = VideoPlayback(clip: movie, asset: asset)
                playback = created
                created.player.play()
                await workspace?.publishCachedVideo(movie, key: key, kind: copy.kind) {
                    permits() && token == request && available == video && scene == .active
                }
            } catch {
                if !Task.isCancelled, token == request, available == video {
                    failed = true
                    failureLog = .init(.video(copy.kind), error: error)
                }
            }
        }
    }
}

@MainActor
private struct ChannelsPlaybackPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var playback: VideoPlayback?
    @State private var verified: StagedChannelsVideo?
    @State private var exportCopy: StagedChannelsVideo?
    @State private var savedCopy = false
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var receivedBytes: UInt64 = 0

    private var available: LinkCard? {
        guard permits(), scene != .background, workspace.phase == .connected, workspace.inbox === store else { return nil }
        return store.channelsCard(for: key)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let card = available {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            ChannelsLinkCardView(card: card, key: key, store: store, workspace: workspace, permits: permits)
                            if let playback {
                                VideoPlayer(player: playback.player)
                                    .frame(minHeight: 240, maxHeight: 440)
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                if let verified, admitsExport(verified) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Button {
                                            guard scene == .active, exportCopy == nil, admitsExport(verified) else { return }
                                            playback.player.pause()
                                            exportCopy = verified
                                        } label: {
                                            Label(savedCopy ? AppLanguage.text("已保存 · 再存一份") : AppLanguage.text("保存视频到「文件」"),
                                                  systemImage: "square.and.arrow.down")
                                                .frame(minHeight: 44)
                                        }
                                        .buttonStyle(.bordered)
                                        if let source = PhotosMediaSource(channels: verified) {
                                            PhotosMediaSaveButton(source: source) {
                                                scene == .active && exportCopy == nil && admitsExport(verified)
                                            }
                                            .id(source.id)
                                        }
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(verified.byteCount), countStyle: .file))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                            } else {
                                VStack(spacing: 12) {
                                    if failed {
                                        Label("暂时无法下载视频", systemImage: "exclamationmark.circle")
                                            .font(.headline)
                                        if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                                    }
                                    if pending != nil {
                                        ProgressView(receivedBytes > 0
                                            ? AppLanguage.text("media.received.pending", defaultValue: "已接收 \(ByteCountFormatter.string(fromByteCount: Int64(receivedBytes), countStyle: .file)) · 尚未校验")
                                            : AppLanguage.text("正在连接视频服务…"))
                                        Button("取消下载", role: .cancel) { clear() }
                                            .frame(minHeight: 44)
                                    } else {
                                        if let source = ChannelsVideoSource(account: workspace.account, key: key, card: card) {
                                            VideoStreamPreview(workspace: workspace, source: .channels(source),
                                                permits: { permits() && workspace.inbox === store },
                                                download: { load(card) })
                                            Text("通过当前微信账户加载，支持 512 MiB 以内的单个视频。")
                                                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                                        } else {
                                            ContentUnavailableView("视频号视频已不可查看", systemImage: "lock")
                                        }
                                    }
                                }
                                .padding().frame(maxWidth: .infinity, minHeight: 230)
                                .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                            }
                        }
                        .padding()
                    }
                } else {
                    ContentUnavailableView("视频号视频已不可查看", systemImage: "lock")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { gallery }
            .navigationTitle("视频号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
        .sheet(item: $exportCopy) { selected in
            if admitsExport(selected) {
                VerifiedAttachmentExporter(file: selected.staging, exportURL: selected.url) { saved in
                    if saved, admitsExport(selected) { savedCopy = true }
                    if exportCopy?.id == selected.id { exportCopy = nil }
                }
            } else {
                ContentUnavailableView("视频已不可保存", systemImage: "lock")
            }
        }
        .task(id: available?.channelsPacket) {
            let request = token
            guard let card = available, let source = ChannelsVideoSource(account: workspace.account, key: key, card: card),
                  let movie = await workspace.restoreCachedChannels(source, permits: {
                      token == request && scene == .active && pending == nil && available == card
                  }), !Task.isCancelled, token == request, pending == nil, scene == .active,
                  movie.canExport(account: workspace.account, key: key, card: available) else { return }
            verified = movie
            playback = VideoPlayback(clip: movie, asset: movie.asset)
        }
        .onChange(of: available?.channelsPacket) { _, _ in clear() }
        .onDisappear { clear() }
    }

    private func admitsExport(_ copy: StagedChannelsVideo) -> Bool {
        verified === copy && copy.canExport(account: workspace.account, key: key, card: available)
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        receivedBytes = 0
        playback?.player.pause()
        playback?.player.replaceCurrentItem(with: nil)
        playback = nil
        exportCopy = nil
        verified = nil
        savedCopy = false
        failed = false
        failureLog = nil
    }

    private func load(_ card: LinkCard) {
        guard scene == .active, pending == nil, available == card,
              let source = ChannelsVideoSource(account: workspace.account, key: key, card: card) else { return }
        let request = UUID()
        token = request
        failed = false
        failureLog = nil
        receivedBytes = 0
        pending = Task {
            defer { if token == request { pending = nil } }
            do {
                let movie = try await workspace.downloadChannels(key, onBytes: { bytes in
                    if token == request { receivedBytes = bytes }
                }, permits: {
                    token == request && source.matches(account: workspace.account, key: key, card: available)
                })
                guard !Task.isCancelled, token == request,
                      movie.canExport(account: workspace.account, key: key, card: available) else { return }
                verified = movie
                playback = VideoPlayback(clip: movie, asset: movie.asset)
            } catch {
                if !Task.isCancelled, token == request,
                   source.matches(account: workspace.account, key: key, card: available) {
                    failed = true
                    failureLog = .init(.channels, error: error)
                }
            }
        }
    }
}

private struct FileSelection: Identifiable {
    let key: MessageKey
    var id: MessageKey { key }
}

private struct AttachmentCard: View {
    let file: AttachedFile
    let status: String?
    let action: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(file.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 5) {
                    let detail = [file.sizeLabel, status].compactMap { $0 }.joined(separator: " · ")
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let action {
                        Image(systemName: action)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }
            Spacer(minLength: 8)
            WeChatFileIconBadge(fileName: file.name, size: CGSize(width: 42, height: 48))
        }
        .frame(minWidth: 210, minHeight: 52, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
private struct ConversationAttachmentReview: View {
    let draft: ConversationAttachmentDraft
    let recipient: String
    let simulated: Bool
    let text: ConversationComposerDraft?
    let quotePreview: String?
    let textPermitted: Bool
    let saveOrder: ([UUID]) -> Void
    let submit: ([UUID], Bool, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var items: [StagedConversationAttachment]
    @State private var includeText: Bool
    @State private var mergeAsImageGroup = true
    @State private var editingPictureIndex: Int?

    init(draft: ConversationAttachmentDraft, recipient: String, simulated: Bool,
         text: ConversationComposerDraft?, quotePreview: String?, textPermitted: Bool,
         saveOrder: @escaping ([UUID]) -> Void, submit: @escaping ([UUID], Bool, Bool) -> Void) {
        self.draft = draft
        self.recipient = recipient
        self.simulated = simulated
        self.text = text
        self.quotePreview = quotePreview
        self.textPermitted = textPermitted
        self.saveOrder = saveOrder
        self.submit = submit
        _items = State(initialValue: draft.items)
        _includeText = State(initialValue: text != nil)
    }

    var body: some View {
        let order = items.map(\.id)
        let bytes = items.reduce(UInt64(0)) { $0 + $1.memoryBytes + $1.stagedBytes }
        let mediaGroupCount = items.filter {
            switch $0 {
            case .picture, .video: return true
            case .file: return false
            }
        }.count
        NavigationStack {
            List {
                Section("发送到") {
                    Label(recipient, systemImage: "bubble.left")
                    LabeledContent("附件合计", value: size(bytes))
                }
                if mediaGroupCount >= 2 {
                    Section {
                        Toggle("合并为图片组发送（\(mediaGroupCount) 项）", isOn: $mergeAsImageGroup)
                    } footer: {
                        Text("开启后将在发送时附带微信媒体分组标识，在会话中折叠为叠放卡片并显示「展开 \(mediaGroupCount)」；关闭则逐条独立显示。")
                    }
                }
                if let text {
                    Section("文字消息") {
                        Toggle("一并发送文字", isOn: $includeText)
                        if includeText {
                            if let quotePreview {
                                Label(quotePreview, systemImage: "quote.bubble")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if text.mentionEveryone {
                                Label("将提醒群内所有人", systemImage: "at").foregroundStyle(.orange)
                            } else if !text.mentions.isEmpty {
                                Text(AppLanguage.text("media.attachment.mentions", defaultValue: "将提及 \(text.mentions.count) 位群成员"))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Text(verbatim: text.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .textSelection(.enabled)
                            if !textPermitted {
                                Text("文字、引用或提及已变化；返回可重新核对。")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if let quotePreview, text == nil || !includeText {
                    let firstSupportsQuote: Bool = {
                        switch items.first {
                        case .picture, .video: return true
                        case .file, nil: return false
                        }
                    }()
                    Section("引用回复") {
                        Label(quotePreview, systemImage: "quote.bubble")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if firstSupportsQuote {
                            Text("将附带引用发送到首项图片或视频。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    if items.isEmpty {
                        ContentUnavailableView("没有待发送的附件", systemImage: "paperclip")
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        HStack(spacing: 12) {
                            Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            attachmentRow(entry)
                        }
                    }
                    .onMove { items.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { items.remove(atOffsets: $0) }
                } header: {
                    Text("附件发送顺序")
                } footer: {
                    Text(simulated ? AppLanguage.text("仅在本机演示，不会上传。") :
                         "点「编辑」可排序或移除。原图和原视频可能保留拍摄信息。选了文字时，文字确认后才发送附件。")
                }
            }
            .navigationTitle("核对附件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
            }
            .sheet(item: Binding(
                get: { editingPictureIndex.map { EditingPictureTarget(index: $0) } },
                set: { editingPictureIndex = $0?.index }
            )) { target in
                if target.index < items.count, case .picture(let pic) = items[target.index] {
                    PreSendImageEditorSheet(jpegData: pic.picture.jpeg) { editedJpeg in
                        if let outPic = OutgoingPicture(jpeg: editedJpeg, original: nil, convertedToJPEG: false) {
                            items[target.index] = .picture(PickedPhoto(picture: outPic, firstFrameOnly: pic.firstFrameOnly))
                        }
                        editingPictureIndex = nil
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 5) {
                    Button { submit(order, includeText, mergeAsImageGroup) } label: {
                        Label(simulated ? AppLanguage.text("本机演示") :
                              (includeText && text?.mentionEveryone == true ? AppLanguage.text("发送并提醒所有人") : AppLanguage.text("发送")),
                              systemImage: "arrow.up.circle.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(items.isEmpty || (includeText && !textPermitted))
                    Button("保留编辑，不发送") { saveOrder(order) }
                        .font(.footnote)
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(.regularMaterial)
            }
        }
    }

    @ViewBuilder
    private func attachmentRow(_ entry: StagedConversationAttachment) -> some View {
        switch entry {
        case .file(let item):
            AttachmentCard(file: item.summary,
                           status: item.summary.sourceSHA256 != nil ? AppLanguage.text("分段上传并回读校验") : nil, action: nil)
        case .picture(let item):
            PhotoBatchThumbnail(jpeg: item.picture.jpeg)
                .frame(width: 64, height: 60)
                .clipped()
            let title = item.picture.original == nil ? AppLanguage.text("压缩图片") :
                (item.picture.convertedToJPEG ? AppLanguage.text("原尺寸 JPEG（已转换）") : AppLanguage.text("原图"))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                if item.firstFrameOnly {
                    Text("动图仅发送首帧")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(size(entry.memoryBytes + entry.stagedBytes)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let idx = items.firstIndex(where: { $0.id == entry.id }) {
                Button {
                    editingPictureIndex = idx
                } label: {
                    Label(AppLanguage.text("编辑"), systemImage: "pencil.tip.crop.circle")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
            }
        case .video(let item):
            if let poster = UIImage(data: item.payload.poster) {
                Image(uiImage: poster).resizable().scaledToFill()
                    .frame(width: 64, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.payload.original == nil ? AppLanguage.text("压缩视频") : AppLanguage.text("原视频及播放版")).font(.subheadline.weight(.semibold))
                Text(AppLanguage.text("media.video.duration", defaultValue: "\(item.payload.seconds) 秒 · \(size(entry.memoryBytes + entry.stagedBytes))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func size(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}

/// Uses the system picker to copy a verified local URL, not a FileWrapper
/// that might load a large attachment back into memory.
struct VerifiedAttachmentExporter: UIViewControllerRepresentable {
    let file: AttachmentStaging
    var exportURL: URL? = nil
    let completion: (Bool) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: (Bool) -> Void

        init(completion: @escaping (Bool) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(!urls.isEmpty)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion(false) }
    }

    func makeCoordinator() -> Coordinator { .init(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [exportURL ?? file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
}

@MainActor
private struct KeepLocalOriginalButton: View {
    let staging: AttachmentStaging
    let url: URL
    let key: MessageKey
    let kind: LocalMediaStatus.Variant
    var quoted = false
    let store: DemoStore
    let workspace: NativeWorkspace
    @State private var kept: Bool?
    @State private var operation: Task<Void, Never>?
    @State private var failed = false

    var body: some View {
        if let kept {
            Button {
                guard operation == nil else { return }
                failed = false
                operation = Task {
                    let saved = await workspace.setOriginalKept(!kept, staging: staging, url: url,
                        key: key, kind: kind, quoted: quoted, in: store)
                    guard !Task.isCancelled else { return }
                    if saved { self.kept = !kept }
                    else { failed = true }
                    operation = nil
                }
            } label: {
                Label(kept ? "取消保留在本机" : "保留在本机", systemImage: kept ? "pin.slash" : "pin")
            }
            .disabled(operation != nil)
            if operation != nil { ProgressView("正在更新本机副本…").font(.caption) }
            if failed {
                Text("无法更新本机副本，请检查剩余空间后重试。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Color.clear.frame(height: 0)
            .accessibilityHidden(true)
            .task(id: staging.id) {
                kept = await workspace.isOriginalKept(staging, key: key, kind: kind, quoted: quoted, in: store)
            }
            .onDisappear { operation?.cancel(); operation = nil }
    }
}

private struct FileDownloadPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var permits: () -> Bool = { true }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var pending: AttachmentStaging?
    @State private var verified: AttachmentStaging?
    @State private var exportSelection: AttachmentStaging?
    @State private var shareStaging: AttachmentStaging?
    @State private var showFileInfoSheet = false
    @State private var transfer: Task<Void, Never>?
    @State private var receivedBytes: UInt64 = 0
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var exported = false
    @State private var userCancelled = false
    @State private var autoStarted = false
    private var checkedCopy: AttachmentStaging? { verified ?? workspace?.cachedFile(key) }

    private var available: AttachedFile? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        guard let file = store.file(for: key), file.protectedPacket != nil else { return nil }
        return file
    }

    var body: some View {
        NavigationStack {
            Group {
                if let file = available {
                    if let staging = checkedCopy {
                        WeChatFilePreviewContent(
                            fileURL: staging.url,
                            fileName: file.name,
                            byteCount: file.byteCount,
                            onOpenExternal: { shareStaging = staging },
                            onSaveToFiles: { exportSelection = staging }
                        )
                    } else {
                        downloadPromptView(file)
                    }
                } else {
                    ContentUnavailableView("文件已不可查看", systemImage: "lock")
                }
            }
            .navigationTitle(available?.name ?? AppLanguage.text("文件"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
                if let file = available, let staging = checkedCopy {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            minimizeToFloatingHub(file: file, staging: staging)
                        } label: {
                            Image(systemName: "rectangle.on.rectangle")
                        }
                        .accessibilityLabel(AppLanguage.text("浮窗"))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { shareStaging = staging } label: {
                                Label(AppLanguage.text("用其他应用打开"), systemImage: "square.and.arrow.up")
                            }
                            Button {
                                if available == file && staging.ready { exportSelection = staging }
                            } label: {
                                Label(AppLanguage.text("保存到「文件」"), systemImage: "folder")
                            }
                            Button {
                                minimizeToFloatingHub(file: file, staging: staging)
                            } label: {
                                Label(AppLanguage.text("浮窗"), systemImage: "rectangle.on.rectangle")
                            }
                            Button { showFileInfoSheet = true } label: {
                                Label(AppLanguage.text("文件信息与本机保留"), systemImage: "info.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .task(id: scene == .active ? available : nil) {
            guard scene == .active, pending == nil, checkedCopy == nil, let file = available else { return }
            if let workspace,
               let cached = await workspace.restoreCachedFile(key, in: store, permits: permits),
               !Task.isCancelled, scene == .active, pending == nil, available == file {
                verified = cached
                return
            }
            guard !Task.isCancelled, scene == .active, pending == nil, checkedCopy == nil,
                  available == file, !failed, !userCancelled, !autoStarted,
                  (file.byteCount ?? 0) <= 50 * 1024 * 1024 else { return }
            autoStarted = true
            download(file)
        }
        .task(id: pending?.id) {
            guard let staging = pending else { return }
            while pending === staging, !Task.isCancelled {
                receivedBytes = min(staging.currentBytes, staging.expectedBytes)
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .sheet(item: $exportSelection) { staging in
            VerifiedAttachmentExporter(file: staging) { saved in
                if saved, available != nil, checkedCopy === staging { exported = true }
                exportSelection = nil
            }
        }
        .sheet(item: $shareStaging) { staging in
            WeChatActivityShareSheet(items: [staging.url])
        }
        .sheet(isPresented: $showFileInfoSheet) {
            if let file = available, let staging = checkedCopy {
                fileInfoSheet(file: file, staging: staging)
            }
        }
        .onChange(of: available) { _, _ in clear() }
        .onChange(of: scene) { _, next in
            if next == .background {
                cancelActiveTransfer()
            }
        }
        .onDisappear { clear() }
    }

    @ViewBuilder
    private func downloadPromptView(_ file: AttachedFile) -> some View {
        VStack(spacing: 18) {
            Spacer()
            WeChatFileIconBadge(fileName: file.name, size: CGSize(width: 76, height: 88))

            VStack(spacing: 6) {
                Text(file.name)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .padding(.horizontal, 28)
                if let sizeLabel = file.sizeLabel {
                    Text(sizeLabel)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let pending {
                VStack(spacing: 10) {
                    ProgressView(value: Double(receivedBytes), total: Double(max(pending.expectedBytes, 1)))
                        .tint(Color(red: 0.027, green: 0.757, blue: 0.376))
                        .frame(maxWidth: 260)
                    let pct = pending.expectedBytes > 0
                        ? Int((Double(receivedBytes) / Double(pending.expectedBytes) * 100).rounded())
                        : 0
                    let statusText = receivedBytes < pending.expectedBytes
                        ? AppLanguage.text("正在下载 \(pct)%")
                        : AppLanguage.text("正在校验文件…")
                    Text("\(statusText) · \(ByteCountFormatter.string(fromByteCount: Int64(receivedBytes), countStyle: .file)) / \(file.sizeLabel ?? "")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button(AppLanguage.text("取消接收"), role: .destructive) {
                        userCancelled = true
                        cancelActiveTransfer()
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
                }
                .padding(.top, 6)
            } else {
                VStack(spacing: 12) {
                    Button {
                        userCancelled = false
                        download(file)
                    } label: {
                        Text(failed ? AppLanguage.text("重新下载") : AppLanguage.text("下载文件"))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: 220, minHeight: 46)
                            .background(Color(red: 0.027, green: 0.757, blue: 0.376), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)

                    if failed {
                        Text("暂时无法获取已校验的文件。请检查连接和剩余存储空间。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                    }
                }
                .padding(.top, 10)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileInfoSheet(file: AttachedFile, staging: AttachmentStaging) -> some View {
        let visual = WeChatFileTypeVisual.resolve(for: file.name)
        return NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        WeChatFileIconBadge(fileName: file.name, size: CGSize(width: 44, height: 50))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.name).font(.headline).lineLimit(3)
                            Text([visual.typeDescription, file.sizeLabel].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    LabeledContent(AppLanguage.text("状态"), value: exported ? AppLanguage.text("已保存到「文件」") : AppLanguage.text("已下载并校验"))
                    Button {
                        showFileInfoSheet = false
                        shareStaging = staging
                    } label: {
                        Label(AppLanguage.text("用其他应用打开"), systemImage: "square.and.arrow.up")
                    }
                    Button {
                        showFileInfoSheet = false
                        if available == file && staging.ready { exportSelection = staging }
                    } label: {
                        Label(AppLanguage.text("保存到「文件」"), systemImage: "folder")
                    }
                    if let workspace {
                        KeepLocalOriginalButton(staging: staging, url: staging.url, key: key, kind: .file,
                                                store: store, workspace: workspace)
                    }
                } footer: {
                    Text(AppLanguage.text("微信校验通过的文件可保留为本机原件或通过系统共享使用其他应用查看。"))
                }
            }
            .navigationTitle(AppLanguage.text("文件信息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("完成")) { showFileInfoSheet = false }
                }
            }
        }
    }

    private func minimizeToFloatingHub(file: AttachedFile, staging: AttachmentStaging) {
        let staged = WeChatFloatingFileStore.stageCopy(from: staging.url, fileName: file.name) ?? staging.url
        FloatingTaskHub.shared.minimize(
            kind: .file,
            title: file.name,
            subtitle: file.sizeLabel ?? "",
            urlString: staged.path
        )
        dismiss()
    }

    private func cancelActiveTransfer() {
        transfer?.cancel()
        transfer = nil
        pending = nil
        receivedBytes = 0
    }

    private func clear() {
        cancelActiveTransfer()
        exportSelection = nil
        shareStaging = nil
        showFileInfoSheet = false
        verified = nil
        failed = false
        failureLog = nil
        exported = false
        autoStarted = false
    }

    private func download(_ file: AttachedFile) {
        guard pending == nil, available == file else { return }
        failed = false
        failureLog = nil
        let staging: AttachmentStaging
        do {
            staging = try AttachmentStaging(file: file)
        } catch {
            failed = true
            failureLog = .init(.file, error: error, stage: .storage)
            return
        }
        pending = staging
        receivedBytes = 0
        transfer = Task {
            defer {
                if pending === staging { pending = nil; transfer = nil }
            }
            do {
                if let workspace { try await workspace.downloadFile(key, into: staging, permits: permits) }
                else { try staging.writeDemo(store.demoFile(for: key)) }
                guard !Task.isCancelled, pending === staging, available == file, staging.ready else { return }
                verified = staging
            } catch {
                if !Task.isCancelled, pending === staging, available == file {
                    failed = true
                    failureLog = .init(.file, error: error)
                }
            }
        }
    }
}

@MainActor
private struct PicturePreviewPanel: View {
    let key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    var quoted = false
    var permits: () -> Bool = { true }
    var gallery: ConversationGalleryControls? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var requested: PictureVariant?
    @State private var picture: PicturePresentation?
    @State private var playingSince: Date?
    @State private var pausedAt: TimeInterval = 0
    @State private var loading = false
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var retryCount = 0
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var previewOperation: UUID?
    @State private var originalOffer: OriginalPictureOffer?
    @State private var originalPending: AttachmentStaging?
    @State private var originalTransfer: Task<Void, Never>?
    @State private var verifiedOriginal: StagedOriginalPicture?
    @State private var transcodedPreview: PicturePresentation?
    @State private var exportingOriginal: StagedOriginalPicture?
    @State private var downloadedBytes: UInt64 = 0
    @State private var originalFailed = false
    @State private var originalFailureLog: DownloadDiagnostic?
    @State private var originalExported = false
    @State private var showChrome = true
    @State private var dismissDragY: CGFloat = 0
    @State private var originalKept: Bool?
    @State private var keepBusy = false
    @State private var saveToast: String?
    private var checkedOriginal: StagedOriginalPicture? { verifiedOriginal ?? (quoted ? nil : workspace?.cachedOriginal(key)) }

    private var offer: AttachedPicture? {
        guard permits() else { return nil }
        if let workspace, workspace.phase != .connected || workspace.inbox !== store { return nil }
        return quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
    }
    private var previews: [PictureVariant] {
        (offer?.variants ?? []).filter { kind in
            kind != .original || (originalOffer?.expectedBytes ?? 0) <= StagedOriginalPicture.maxOriginalPreviewBytes
        }
    }
    private var previewVariant: PictureVariant? {
        requested.flatMap { previews.contains($0) ? $0 : nil } ?? previews.first
    }
    private var requestID: String {
        (previewVariant?.rawValue ?? "none") + ":" + String(retryCount) + (scene == .active ? ":active" : "")
    }

    var body: some View {
        let immediateCached = (!quoted && scene == .active)
            ? workspace?.cachedConversationPicture(key, in: store, cachedOnly: true)
            : nil
        let displayedPicture = transcodedPreview ?? picture ?? immediateCached
        let backdropOpacity = max(0.25, 1.0 - Double(abs(dismissDragY)) / 420.0)
        ZStack {
            Color.black.opacity(backdropOpacity).ignoresSafeArea()
            if offer != nil {
                if let displayedPicture {
                    GeometryReader { proxy in
                        let canvas = ConversationPictureCanvas(
                            viewport: proxy.size,
                            pixels: displayedPicture.images.first.map { CGSize(width: $0.width, height: $0.height) } ?? .zero,
                            animated: displayedPicture.isAnimated,
                            zoom: zoom,
                            pinch: pinch
                        )
                        let zoomed = (zoom * pinch) > 1.01
                        ScrollView([.vertical, .horizontal]) {
                            pictureCanvas(displayedPicture)
                                .frame(width: canvas.size.width, height: canvas.size.height)
                                .contentShape(Rectangle())
                                .accessibilityLabel(displayedPicture.isAnimated ? AppLanguage.text("动图预览") : AppLanguage.text("图片预览"))
                        }
                        .scrollDisabled(!zoomed)
                        .offset(y: zoomed ? 0 : dismissDragY)
                        .scaleEffect(zoomed ? 1.0 : max(0.72, 1.0 - abs(dismissDragY) / 700.0))
                        .simultaneousGesture(DragGesture(minimumDistance: 14)
                            .onChanged { value in
                                guard !zoomed else { return }
                                let dx = value.translation.width
                                let dy = value.translation.height
                                if abs(dy) > abs(dx) {
                                    dismissDragY = dy
                                }
                            }
                            .onEnded { value in
                                guard !zoomed else {
                                    dismissDragY = 0
                                    return
                                }
                                let dx = value.translation.width
                                let dy = value.translation.height
                                if abs(dy) > abs(dx),
                                   abs(dy) > 105 || abs(value.predictedEndTranslation.height) > 220 {
                                    dismiss()
                                    return
                                }
                                if scene == .active, let gallery, abs(dx) > abs(dy),
                                   let direction = ConversationMediaEntry.swipe(
                                    horizontal: Double(dx), vertical: Double(dy)) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    gallery.move(direction)
                                }
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    dismissDragY = 0
                                }
                            }, including: !zoomed ? .all : .none)
                        .simultaneousGesture(MagnificationGesture()
                            .updating($pinch) { value, state, _ in state = value }
                            .onEnded { scale in zoom = min(max(zoom * scale, 1), 4) })
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                zoom = zoom > 1.05 ? 1 : 2.5
                            }
                        }
                        .onTapGesture {
                            if zoom <= 1.01 && originalPending == nil {
                                dismiss()
                            } else {
                                withAnimation(.easeInOut(duration: 0.18)) { showChrome.toggle() }
                            }
                        }
                        .contextMenu {
                            Button {
                                Task { await saveCurrentToPhotos(displayedPicture.images[0]) }
                            } label: {
                                Label(AppLanguage.text("保存图片到相册"), systemImage: "arrow.down.to.line")
                            }
                            if let originalOffer, checkedOriginal == nil, originalPending == nil {
                                Button { downloadOriginal(originalOffer) } label: {
                                    Label(AppLanguage.text("查看原图"), systemImage: "photo")
                                }
                            }
                            if let original = checkedOriginal, original.ready {
                                Button {
                                    guard permits(), scene == .active else { return }
                                    exportingOriginal = original
                                } label: {
                                    Label(AppLanguage.text("保存到「文件」"), systemImage: "folder")
                                }
                            }
                            if let gallery {
                                Button { gallery.locate() } label: {
                                    Label(AppLanguage.text("定位到聊天位置"), systemImage: "scope")
                                }
                            }
                        }
                    }
                    .ignoresSafeArea()

                    if loading && picture == nil {
                        VStack {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini).tint(.white)
                                Text(AppLanguage.text("加载清晰图中…"))
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.top, 56)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                    }
                } else if loading {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label(previewVariant == nil && originalOffer != nil ? AppLanguage.text("可下载原图")
                              : (failed ? AppLanguage.text("暂时无法加载图片") : AppLanguage.text("准备预览")), systemImage: "photo")
                            .foregroundStyle(.white)
                    } description: {
                        Text(previewVariant == nil && originalOffer != nil ? AppLanguage.text("这张图没有可用的小图预览。")
                             : (failed ? AppLanguage.text("请检查连接，或尝试其他版本。") : AppLanguage.text("按需获取，不会自动保存。")))
                            .foregroundStyle(.white.opacity(0.75))
                    } actions: {
                        if failed {
                            Button("重试") { retryCount += 1 }
                                .buttonStyle(.borderedProminent)
                            if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if showChrome && abs(dismissDragY) < 12 {
                    VStack {
                        photoTopBar
                        Spacer()
                        photoBottomBar(displayedPicture: displayedPicture)
                    }
                    .transition(.opacity)
                }
            } else {
                ZStack {
                    ContentUnavailableView("图片已不可查看", systemImage: "lock",
                                           description: Text("消息可能已撤回，或账户已断开。"))
                        .foregroundStyle(.white)
                    VStack {
                        HStack {
                            Button { dismiss() } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .background(.white.opacity(0.16), in: Circle())
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        Spacer()
                    }
                }
            }

            if let saveToast {
                Text(saveToast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.78), in: Capsule())
                    .transition(.opacity)
                    .zIndex(20)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: requestID) {
            await load()
            // A previously verified derivative is local-only on revisit.
            if !Task.isCancelled, scene == .active, offer != nil, let workspace, checkedOriginal == nil,
               picture == nil || previewVariant == .original,
               originalPending == nil, let stage = try? StagedOriginalPicture.prepare(.unannounced),
               let copy = try? await workspace.transcodedPicture(key, into: stage, quoted: quoted,
                   cachedOnly: true, permits: permits), let bytes = await copy.displayStill(),
               !Task.isCancelled, originalPending == nil, scene == .active {
                transcodedPreview = try? await PicturePreviewPayload.still(bytes, limited: false).presentation()
            }
        }
        .task(id: checkedOriginal?.id) {
            guard let orig = checkedOriginal, let workspace else {
                originalKept = nil
                return
            }
            originalKept = await workspace.isOriginalKept(orig.staging, key: key, kind: .originalImage, quoted: quoted, in: store)
        }
        .task(id: originalPending?.id) {
            guard let staging = originalPending else { return }
            while originalPending === staging, !Task.isCancelled {
                downloadedBytes = min(staging.currentBytes, staging.boundary.limit)
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        .sheet(item: $exportingOriginal) { original in
            VerifiedAttachmentExporter(file: original.staging, exportURL: original.url) { saved in
                if saved, offer != nil, checkedOriginal?.id == original.id { originalExported = true }
                exportingOriginal = nil
            }
        }
        .onChange(of: offer, initial: true) { _, next in
            clearOriginal()
            clearPreview()
            originalOffer = next.flatMap { _ in workspace?.originalPictureOffer(key, quoted: quoted) }
            retryCount += 1
        }
        .onChange(of: requested) { _, _ in transcodedPreview = nil }
        .onChange(of: scene) { _, phase in
            if phase != .active { pausePlayback() }
            if phase == .background { clearPreview(); clearOriginal() }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { pausePlayback() }
        }
        .onDisappear { clearPreview(); clearOriginal() }
    }

    @ViewBuilder
    private var photoTopBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            Spacer()
            if let gallery, gallery.count > 0 {
                HStack(spacing: 6) {
                    Button { gallery.move(.previous) } label: {
                        Image(systemName: "chevron.backward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .disabled(gallery.position <= 0)
                    .opacity(gallery.position <= 0 ? 0.35 : 1)
                    Text("\(gallery.position + 1) / \(gallery.count)")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                    Button { gallery.move(.next) } label: {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .disabled(gallery.position + 1 >= gallery.count)
                    .opacity(gallery.position + 1 >= gallery.count ? 0.35 : 1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.45), in: Capsule())
            }
            Spacer()
            HStack(spacing: 8) {
                if previews.count > 1 {
                    Menu {
                        ForEach(previews) { variant in
                            Button {
                                guard !loading && originalPending == nil else { return }
                                requested = variant
                            } label: {
                                if variant == (previewVariant ?? .standard) {
                                    Label(variant.title, systemImage: "checkmark")
                                } else {
                                    Text(variant.title)
                                }
                            }
                        }
                    } label: {
                        Text((previewVariant ?? .standard).title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.45), in: Capsule())
                    }
                }
                if let gallery {
                    Button { gallery.locate() } label: {
                        Image(systemName: "scope")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("定位原消息")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    @ViewBuilder
    private func photoBottomBar(displayedPicture: PicturePresentation?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if transcodedPreview != nil {
                Text(AppLanguage.text("转码副本 · 非原图"))
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.45), in: Capsule())
            } else if originalFailed {
                Text(AppLanguage.text("未取得可校验的原图，可查看已加载版本或检查网络。"))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
            }
            HStack(spacing: 10) {
                if let staging = originalPending {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini).tint(.white)
                        switch staging.boundary {
                        case .exact(let size) where size > 0:
                            let pct = Int((min(1.0, Double(downloadedBytes) / Double(size)) * 100).rounded())
                            Text(downloadedBytes == size
                                 ? AppLanguage.text("校验原图…")
                                 : AppLanguage.text("下载原图 \(pct)%"))
                                .font(.caption.monospacedDigit().weight(.medium))
                        default:
                            Text(downloadedBytes > 0
                                 ? AppLanguage.text("已接收 \(pictureSizeLabel(downloadedBytes))")
                                 : AppLanguage.text("下载原图…"))
                                .font(.caption.monospacedDigit().weight(.medium))
                        }
                        Button { clearOriginal() } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                } else if let original = checkedOriginal {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color(red: 0.03, green: 0.76, blue: 0.38))
                        Text(AppLanguage.text("已下载原图 · \(pictureSizeLabel(original.byteCount))"))
                            .font(.caption.monospacedDigit().weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.5), in: Capsule())
                } else if let originalOffer {
                    Button { downloadOriginal(originalOffer) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: originalFailed ? "arrow.clockwise" : "photo")
                                .font(.caption.weight(.semibold))
                            Text(originalFailed
                                 ? AppLanguage.text("重试原图")
                                 : (originalOffer.expectedBytes.map { "查看原图 (\(pictureSizeLabel($0)))" } ?? AppLanguage.text("查看原图")))
                                .font(.caption.monospacedDigit().weight(.medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.55), in: Capsule())
                    }
                    .disabled(loading || scene != .active)
                } else if let displayedPicture, displayedPicture.isAnimated {
                    Button { togglePlayback(displayedPicture) } label: {
                        Label(playingSince == nil ? AppLanguage.text("播放动图") : AppLanguage.text("暂停动图"),
                              systemImage: playingSince == nil ? "play.fill" : "pause.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }

                Spacer()

                if let displayedPicture {
                    Button {
                        Task { await saveCurrentToPhotos(displayedPicture.images[0]) }
                    } label: {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .accessibilityLabel(AppLanguage.text("保存到相册"))
                }

                Menu {
                    if let displayedPicture {
                        Button {
                            Task { await saveCurrentToPhotos(displayedPicture.images[0]) }
                        } label: {
                            Label(AppLanguage.text("保存到相册"), systemImage: "photo.badge.arrow.down")
                        }
                    }
                    if let original = checkedOriginal, original.ready {
                        Button {
                            guard permits(), scene == .active else { return }
                            exportingOriginal = original
                        } label: {
                            Label(originalExported ? AppLanguage.text("再存原图到「文件」") : AppLanguage.text("保存原图到「文件」"),
                                  systemImage: "folder")
                        }
                        if let workspace, let kept = originalKept {
                            Button {
                                guard !keepBusy else { return }
                                keepBusy = true
                                Task {
                                    let saved = await workspace.setOriginalKept(
                                        !kept, staging: original.staging, url: original.url,
                                        key: key, kind: .originalImage, quoted: quoted, in: store)
                                    if !Task.isCancelled {
                                        keepBusy = false
                                        if saved {
                                            originalKept = !kept
                                            showPhotoToast(!kept ? AppLanguage.text("已保留原图在本机") : AppLanguage.text("已取消保留"))
                                        } else {
                                            showPhotoToast(AppLanguage.text("更新保留状态失败"))
                                        }
                                    }
                                }
                            } label: {
                                Label(kept ? AppLanguage.text("取消保留原图") : AppLanguage.text("保留原图在本机"),
                                      systemImage: kept ? "pin.slash" : "pin")
                            }
                        }
                    }
                    if let gallery {
                        Button { gallery.locate() } label: {
                            Label(AppLanguage.text("定位到聊天位置"), systemImage: "scope")
                        }
                    }
                    if let log = originalFailureLog ?? failureLog {
                        Button {
                            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: log.report]], options: [
                                .localOnly: true, .expirationDate: Date().addingTimeInterval(600)
                            ])
                            showPhotoToast(AppLanguage.text("已复制诊断日志"))
                        } label: {
                            Label(AppLanguage.text("复制诊断日志"), systemImage: "doc.on.doc")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                        .background(.black.opacity(0.5), in: Circle())
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private func showPhotoToast(_ text: String) {
        withAnimation { saveToast = text }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if saveToast == text {
                withAnimation { saveToast = nil }
            }
        }
    }

    private func saveCurrentToPhotos(_ displayImage: CGImage) async {
        guard permits(), scene == .active, offer != nil else { return }
        let source: PhotosMediaSource?
        if let orig = checkedOriginal, orig.ready, let origSource = PhotosMediaSource(picture: orig) {
            source = origSource
        } else {
            source = try? PhotosMediaSource.displayStill(displayImage)
        }
        guard let source else {
            showPhotoToast(AppLanguage.text("当前图片暂时无法保存"))
            return
        }
        let outcome = await BatchPhotosExporter.saveAll([source]) {
            permits() && scene == .active && offer != nil
        }
        if outcome.saved > 0 {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showPhotoToast(checkedOriginal != nil ? AppLanguage.text("原图已保存到相册") : AppLanguage.text("已保存到相册"))
        } else {
            showPhotoToast(outcome.permissionDenied ? AppLanguage.text("请在系统「设置」中允许保存照片") : AppLanguage.text("保存失败，请重试"))
        }
    }

    @ViewBuilder
    private func pictureCanvas(_ picture: PicturePresentation) -> some View {
        if picture.isAnimated {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: playingSince == nil)) { tick in
                let elapsed = position(at: tick.date)
                let ended = picture.endTime.map { elapsed >= $0 } ?? false
                Image(decorative: picture.images[picture.frameIndex(at: elapsed)], scale: 1)
                    .resizable().scaledToFit()
                    .onChange(of: ended) { _, finished in
                        if finished, let end = picture.endTime {
                            playingSince = nil
                            pausedAt = end
                        }
                    }
            }
        } else {
            Image(decorative: picture.images[0], scale: 1).resizable().scaledToFit()
        }
    }

    private func position(at date: Date) -> TimeInterval {
        pausedAt + (playingSince.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    private func togglePlayback(_ picture: PicturePresentation) {
        guard scene == .active else { return }
        if playingSince != nil {
            pausePlayback()
        } else {
            if let end = picture.endTime, pausedAt >= end { pausedAt = 0 }
            playingSince = .now
        }
    }

    private func pausePlayback() {
        guard playingSince != nil else { return }
        pausedAt = position(at: .now)
        playingSince = nil
    }

    private func clearPreview() {
        picture = nil
        playingSince = nil
        pausedAt = 0
    }

    private func pictureSizeLabel(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func clearOriginal() {
        originalTransfer?.cancel()
        originalTransfer = nil
        originalPending = nil
        exportingOriginal = nil
        verifiedOriginal = nil
        transcodedPreview = nil
        downloadedBytes = 0
        originalFailed = false
        originalFailureLog = nil
        originalExported = false
    }

    private func downloadOriginal(_ originalOffer: OriginalPictureOffer) {
        guard originalPending == nil, scene == .active, let workspace, let offer,
              workspace.originalPictureOffer(key, quoted: quoted) == originalOffer else { return }
        originalFailed = false
        originalFailureLog = nil
        let staging: AttachmentStaging
        do { staging = try StagedOriginalPicture.prepare(originalOffer) }
        catch {
            originalFailed = true
            originalFailureLog = .init(.originalPicture, error: error, stage: .storage)
            return
        }
        originalPending = staging
        downloadedBytes = 0
        originalTransfer = Task {
            var activeStage = staging
            defer {
                if originalPending === activeStage { originalPending = nil; originalTransfer = nil }
            }
            do {
                let result = try await workspace.downloadOriginalPicture(key, into: staging, quoted: quoted, permits: permits)
                guard !Task.isCancelled, originalPending === staging, self.offer == offer,
                      scene == .active, result.ready else { return }
                verifiedOriginal = result
                transcodedPreview = nil
            } catch {
                guard !Task.isCancelled, originalPending === activeStage, self.offer == offer else { return }
                let originalError = DownloadDiagnostic(.originalPicture, error: error)
                if let failure = error as? DownloadDiagnostic.Failure,
                   [.unavailable, .integrity, .unsupported].contains(failure.code),
                   let derivativeStage = try? StagedOriginalPicture.prepare(.unannounced) {
                    activeStage = derivativeStage
                    originalPending = derivativeStage
                    if let copy = try? await workspace.transcodedPicture(key, into: derivativeStage,
                        quoted: quoted, cachedOnly: false, permits: permits),
                       let bytes = await copy.displayStill(),
                       let preview = try? await PicturePreviewPayload.still(bytes, limited: false).presentation(),
                       !Task.isCancelled, originalPending === activeStage, scene == .active, self.offer == offer {
                        transcodedPreview = preview
                        return
                    }
                }
                if !Task.isCancelled, originalPending === activeStage, self.offer == offer {
                    originalFailed = true
                    originalFailureLog = originalError
                }
            }
        }
    }

    private func load() async {
        guard scene == .active, let offer, let variant = previewVariant else {
            clearPreview()
            loading = false
            return
        }
        let operation = UUID()
        previewOperation = operation
        clearPreview()
        zoom = 1
        failed = false
        failureLog = nil
        loading = true
        defer { if previewOperation == operation { loading = false } }
        do {
            let shown: PicturePresentation
            if let workspace { shown = try await workspace.previewPicture(key, using: variant, quoted: quoted, permits: permits) }
            else {
                let demo = try store.demoPicture(for: key, variant: variant)
                shown = try await PicturePreviewPayload.still(demo, limited: false).presentation()
            }
            guard !Task.isCancelled, previewOperation == operation, self.offer == offer,
                  scene == .active else { return }
            picture = shown
            if shown.isAnimated && !reduceMotion { playingSince = .now }
        } catch {
            if !Task.isCancelled, previewOperation == operation, self.offer == offer {
                failed = true
                failureLog = .init(.picturePreview, error: error)
            }
        }
    }
}

@MainActor
private struct MemberPicker: View {
    let chat: Chat
    let store: DemoStore
    let workspace: NativeWorkspace?
    @Binding var chosen: [String]
    @Binding var everyone: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var query = ""
    @State private var limit = 50
    @State private var fetching = false
    @State private var failed = false
    @State private var refreshed = false

    private var visible: Bool { scene == .active && (workspace.map { $0.phase == .connected && $0.inbox === store } ?? true) }
    private var offersEveryone: Bool { refreshed && store.canOfferMentionEveryone(in: chat.id) }

    var body: some View {
        NavigationStack {
            List {
                if !visible {
                    ContentUnavailableView("账户已断开", systemImage: "lock")
                } else {
                    let members = store.mentionChoices(chat.id)
                    let matches = store.matchingGroupMembers(members, query: query)
                    if workspace != nil && GroupCreationDraft.validRoom(chat.id) {
                        Section {
                            if offersEveryone {
                                Button {
                                    everyone.toggle()
                                    if everyone { chosen = [] }
                                } label: {
                                    HStack {
                                        Label(AppLanguage.text("group.mention.everyone", defaultValue: "@所有人"), systemImage: "person.3")
                                        Spacer()
                                        if everyone { Image(systemName: "checkmark.circle.fill").accessibilityHidden(true) }
                                    }
                                }
                                .accessibilityValue(everyone ? AppLanguage.text("已选") : AppLanguage.text("未选"))
                            } else if fetching {
                                ProgressView("正在核验群权限")
                            } else if failed {
                                Button("重新核验群权限") { Task { await refresh() } }
                            } else {
                                Label("当前无法使用 @所有人", systemImage: "lock").foregroundStyle(.secondary)
                            }
                        } footer: {
                            Text("仅群主或管理员可使用。不能与单个成员一起选择，发送前需再次确认。")
                        }
                    }
                    if members.isEmpty {
                        ContentUnavailableView("暂无已核实的群成员", systemImage: "person.2",
                                               description: Text("更新群成员名单后再选择。"))
                        if workspace != nil {
                            Button {
                                Task { await refresh() }
                            } label: {
                                if fetching { ProgressView("正在更新群成员") }
                                else { Label("更新群成员", systemImage: "arrow.clockwise") }
                            }
                            .disabled(fetching)
                            if failed { Text("未能更新，未变更当前选择").foregroundStyle(.secondary) }
                        }
                    } else {
                        if matches.isEmpty {
                            ContentUnavailableView("没有匹配的群成员", systemImage: "magnifyingglass",
                                                   description: Text("试试群昵称、好友备注、昵称或账号。"))
                        }
                        ForEach(matches.prefix(limit)) { member in
                            Button {
                                guard visible, !everyone, store.permitsMentions([member.id], in: chat.id) else { return }
                                if let index = chosen.firstIndex(of: member.id) { chosen.remove(at: index) }
                                else if chosen.count < 128 { chosen.append(member.id) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(member.displayName).foregroundStyle(.primary)
                                        let details = store.memberSearchDetails(member)
                                        if !details.isEmpty {
                                            Text(verbatim: details.joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                        }
                                        if member.displayName != member.id { Text(member.id).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                    Image(systemName: chosen.contains(member.id) ? "checkmark.circle.fill" : "circle")
                                        .accessibilityHidden(true)
                                }.frame(minHeight: 44)
                            }
                            .accessibilityValue(chosen.contains(member.id) ? AppLanguage.text("已选") : AppLanguage.text("未选"))
                            .disabled(everyone)
                        }
                        if matches.count > limit { Button("显示更多成员") { limit += 50 } }
                    }
                }
            }
            .navigationTitle("提及群成员")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "群昵称、备注或账号")
            .onChange(of: query) { limit = 50 }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(everyone ? AppLanguage.text("完成（所有人）") : (chosen.isEmpty ? AppLanguage.text("完成") : AppLanguage.text("group.mention.done", defaultValue: "完成（\(chosen.count)）"))) { dismiss() }
                }
            }
        }
        .task { await refresh() }
    }

    private func refresh() async {
        guard visible, let workspace, !fetching, !Task.isCancelled else { return }
        fetching = true
        defer { fetching = false }
        refreshed = await workspace.refreshRoster(chat.id)
        guard !Task.isCancelled, visible else { return }
        failed = !refreshed
        if !offersEveryone { everyone = false }
    }
}

private struct QuotedMediaSelection: Identifiable {
    let key: MessageKey
    let image: Bool
    var id: MessageKey { key }
}

private struct QuotedContext: View {
    let preview: DemoStore.QuotePreview
    let reveal: (String) -> Void

    var body: some View {
        switch preview {
        case .available(let id, let text):
            Button { reveal(id) } label: {
                chip("引用原消息", text: text, symbol: "quote.bubble", link: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint("定位到此会话中的原消息")
        case .embedded(let excerpt, let localID):
            let chipTitle = excerpt.partialText != nil ? "引用部分内容" : "引用片段"
            if let localID {
                Button { reveal(localID) } label: {
                    chip(chipTitle, text: excerpt.label, symbol: "quote.bubble", link: true)
                }
                .buttonStyle(.plain)
                .accessibilityHint("定位到此会话中的原消息")
            } else {
                chip("\(chipTitle) · 原消息不在本机", text: excerpt.label, symbol: "quote.bubble", link: false)
            }
        case .recalled:
            chip("引用", text: "原消息已撤回", symbol: "arrow.uturn.backward", link: false)
        case .unverified:
            chip("引用", text: "暂无法核实原消息状态", symbol: "quote.bubble", link: false)
        case .missing:
            chip("引用", text: "原消息不在本机", symbol: "quote.bubble", link: false)
        }
    }

    private func chip(_ title: String, text: String, symbol: String, link: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2.weight(.semibold))
                Text(verbatim: WeChatEmojiDisplay.bundled.render(text))
                    .font(.footnote)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            if link {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .frame(minHeight: link ? 44 : 34)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }
}

private struct PartialQuoteSelectableTextView: UIViewRepresentable {
    let text: String
    @Binding var selectedText: String

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var selectedText: String
        let fullText: String

        init(fullText: String, selectedText: Binding<String>) {
            self.fullText = fullText
            self._selectedText = selectedText
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let range = textView.selectedRange
            guard range.length > 0, let swiftRange = Range(range, in: fullText) else {
                if !selectedText.isEmpty { selectedText = "" }
                return
            }
            let picked = String(fullText[swiftRange])
            if picked != selectedText { selectedText = picked }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(fullText: text, selectedText: $selectedText)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.backgroundColor = .clear
        tv.font = .preferredFont(forTextStyle: .body)
        tv.textColor = .label
        tv.text = text
        tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        tv.delegate = context.coordinator
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }
}

private struct PartialQuotePickerSheet: View {
    let fullText: String
    let onConfirm: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedText = ""

    private var segments: [String] {
        fullText
            .components(separatedBy: CharacterSet(charactersIn: "\n。！？；!?;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != fullText }
    }

    private var validSelection: String? {
        guard !selectedText.isEmpty, selectedText != fullText, fullText.contains(selectedText) else {
            return nil
        }
        return selectedText
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(AppLanguage.text("长按选择需要引用的文字片段，或轻点下方快捷分句："))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                PartialQuoteSelectableTextView(text: fullText, selectedText: $selectedText)
                    .frame(minHeight: 150, maxHeight: 280)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)

                if !segments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(segments.prefix(12).enumerated()), id: \.offset) { _, seg in
                                Button {
                                    selectedText = seg
                                } label: {
                                    Text(seg)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(selectedText == seg ? Color.accentColor.opacity(0.18) : Color(.secondarySystemGroupedBackground),
                                                    in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }

                if let validSelection {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLanguage.text("已选引用内容"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: validSelection)
                            .font(.footnote)
                            .lineLimit(3)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 16)
                }

                Spacer()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(AppLanguage.text("引用部分文字"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("引用所选文字")) {
                        guard let validSelection else { return }
                        onConfirm(validSelection)
                        dismiss()
                    }
                    .disabled(validSelection == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

@MainActor
private struct ImageGroupBubble: View {
    let groupID: String
    let messages: [ChatMessage]
    let initialIndex: Int
    let highlighted: Bool
    let saving: Bool
    let senderName: String?
    let avatarChat: Chat?
    let roomID: String?
    let store: DemoStore
    let workspace: NativeWorkspace?
    let canView: Bool
    let canSend: Bool
    let onOpenMessage: (ChatMessage) -> Void
    let onSaveTargets: ([ChatMessage]) -> Void
    let onExpand: () -> Void
    let onQuote: (ChatMessage) -> Void
    let onTapAvatar: (() -> Void)?
    let onPat: (() -> Void)?

    @Environment(\.scenePhase) private var scenePhase
    @State private var currentIndex: Int
    @State private var dragOffset: CGFloat = 0
    @State private var isHorizontalDragging = false
    @State private var prefetchReader = UUID()

    init(groupID: String, messages: [ChatMessage], initialIndex: Int, highlighted: Bool,
         saving: Bool, senderName: String?, avatarChat: Chat?, roomID: String?,
         store: DemoStore, workspace: NativeWorkspace?, canView: Bool, canSend: Bool,
         onOpenMessage: @escaping (ChatMessage) -> Void,
         onSaveTargets: @escaping ([ChatMessage]) -> Void,
         onExpand: @escaping () -> Void,
         onQuote: @escaping (ChatMessage) -> Void,
         onTapAvatar: (() -> Void)? = nil,
         onPat: (() -> Void)? = nil) {
        self.groupID = groupID
        self.messages = messages
        self.initialIndex = initialIndex
        self.highlighted = highlighted
        self.saving = saving
        self.senderName = senderName
        self.avatarChat = avatarChat
        self.roomID = roomID
        self.store = store
        self.workspace = workspace
        self.canView = canView
        self.canSend = canSend
        self.onOpenMessage = onOpenMessage
        self.onSaveTargets = onSaveTargets
        self.onExpand = onExpand
        self.onQuote = onQuote
        self.onTapAvatar = onTapAvatar
        self.onPat = onPat
        let clamped = min(max(0, initialIndex), max(0, messages.count - 1))
        _currentIndex = State(initialValue: clamped)
    }

    private var safeIndex: Int {
        min(max(0, currentIndex), max(0, messages.count - 1))
    }

    private var displayCount: Int {
        max(messages.count, messages.compactMap(\.imageGroupCount).max() ?? messages.count)
    }

    private var visibleCards: [(offset: Int, message: ChatMessage)] {
        guard !messages.isEmpty else { return [] }
        let start = safeIndex
        let end = min(messages.count, start + 3)
        return (start..<end).map { ($0 - start, messages[$0]) }
    }

    private var photoTargets: [ChatMessage] {
        messages.filter {
            $0.attachedImage != nil || store.sentMediaReference(for: $0, cachedOnly: true)?.kind == .picture
        }
    }

    private func cardScale(at depth: CGFloat) -> CGFloat {
        max(0.78, 1.0 - 0.07 * max(0, depth))
    }

    private func cardOffsetX(at depth: CGFloat, direction: CGFloat) -> CGFloat {
        let clamped = max(0, depth)
        let mag: CGFloat = clamped <= 1 ? 11 * clamped : 11 + 9 * (clamped - 1)
        return direction * mag
    }

    private func cardRotation(at depth: CGFloat, direction: CGFloat) -> Double {
        let clamped = Double(max(0, depth))
        let deg = clamped <= 1 ? 2.2 * clamped : 2.2 + 2.0 * (clamped - 1)
        return Double(direction) * deg
    }

    private func cardMaskAlpha(at depth: CGFloat) -> Double {
        min(0.32, 0.12 * Double(max(0, depth)))
    }

    private func cardBorderOpacity(at depth: Int) -> Double {
        switch depth {
        case 0: return 0.18
        case 1: return 0.12
        default: return 0.08
        }
    }

    private func hasAnyError(in cards: [(offset: Int, message: ChatMessage)]) -> Bool {
        guard let workspace else { return false }
        return cards.contains { _, msg in
            workspace.automaticMediaActivity.rows(for: msg.key).contains { $0.phase == .unavailable }
        }
    }

    var body: some View {
        let first = messages[0]
        let activeMessage = messages[safeIndex]
        let cards = visibleCards
        let activeIsVideo = activeMessage.attachedVideo != nil || store.sentMediaReference(for: activeMessage, cachedOnly: true)?.kind == .video
        let fanDirection: CGFloat = first.outgoing ? -1 : 1
        let stackSidePadding: CGFloat = cards.count >= 3 ? 20 : (cards.count == 2 ? 11 : 0)
        let anyError = hasAnyError(in: cards)
        let forwardProgress = min(1, max(0, -dragOffset / 120))
        let backwardProgress = min(1, max(0, dragOffset / 120))

        let expandPill = Button {
            onExpand()
        } label: {
            HStack(spacing: 4) {
                if saving {
                    ProgressView()
                        .controlSize(.mini)
                } else if anyError {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Image(systemName: "rectangle.stack")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text("展开 \(displayCount)")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.secondarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开图片组，共 \(displayCount) 项")

        let swipeGesture = DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if !isHorizontalDragging {
                    guard abs(dx) > abs(dy) * 1.15 else { return }
                    isHorizontalDragging = true
                }
                if (safeIndex == 0 && dx > 0) || (safeIndex >= messages.count - 1 && dx < 0) {
                    dragOffset = dx * 0.25
                } else {
                    dragOffset = max(-140, min(140, dx))
                }
            }
            .onEnded { value in
                let wasDragging = isHorizontalDragging
                isHorizontalDragging = false
                guard wasDragging else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { dragOffset = 0 }
                    return
                }
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                if (dx < -42 || predicted < -85), safeIndex + 1 < messages.count {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        currentIndex = safeIndex + 1
                        dragOffset = 0
                    }
                } else if (dx > 42 || predicted > 85), safeIndex > 0 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
                        currentIndex = safeIndex - 1
                        dragOffset = 0
                    }
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                }
            }

        let stackDeck = ZStack(alignment: .center) {
            ForEach(Array(cards.reversed()), id: \.message.key) { item in
                let depth = item.offset
                let isFront = depth == 0
                let effectiveDepth: CGFloat = {
                    if isFront { return 0 }
                    if dragOffset < 0 { return max(0, CGFloat(depth) - forwardProgress) }
                    if dragOffset > 0 && safeIndex > 0 { return CGFloat(depth) + backwardProgress }
                    return CGFloat(depth)
                }()
                let xShift: CGFloat = isFront
                    ? (dragOffset < 0 ? dragOffset : dragOffset * 0.15)
                    : cardOffsetX(at: effectiveDepth, direction: fanDirection)
                let tiltAngle: Angle = isFront
                    ? .degrees(dragOffset < 0 ? Double(dragOffset / 32) : Double(fanDirection) * Double(backwardProgress) * 1.5)
                    : .degrees(cardRotation(at: effectiveDepth, direction: fanDirection))
                let frontOpacity: Double = isFront && dragOffset < 0 ? Double(1 - forwardProgress * 0.35) : 1.0

                ImageGroupCardView(
                    message: item.message,
                    store: store,
                    workspace: workspace,
                    canView: canView,
                    isActive: isFront,
                    maskAlpha: isFront ? 0 : cardMaskAlpha(at: effectiveDepth)
                )
                .frame(width: 168, height: 214)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(cardBorderOpacity(at: depth)), lineWidth: 0.5)
                }
                .scaleEffect(isFront && dragOffset > 0 && safeIndex > 0 ? max(0.93, 1.0 - 0.07 * backwardProgress) : cardScale(at: effectiveDepth))
                .offset(x: xShift, y: 0)
                .rotationEffect(tiltAngle, anchor: .bottom)
                .opacity(frontOpacity)
                .zIndex(Double(3 - depth))
            }

            if dragOffset > 0, safeIndex > 0 {
                let prevMsg = messages[safeIndex - 1]
                ImageGroupCardView(
                    message: prevMsg,
                    store: store,
                    workspace: workspace,
                    canView: canView,
                    isActive: true,
                    maskAlpha: 0
                )
                .frame(width: 168, height: 214)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.primary.opacity(0.18), lineWidth: 0.5)
                }
                .offset(x: -140 * (1 - backwardProgress), y: 0)
                .rotationEffect(.degrees(Double(-6 * (1 - backwardProgress))), anchor: .bottom)
                .zIndex(5)
            }
        }
        .overlay(alignment: .topTrailing) {
            if displayCount > 1 {
                Text("\(safeIndex + 1)/\(displayCount)")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if messages.count > 1 && messages.count <= 9 {
                HStack(spacing: 4) {
                    ForEach(0..<messages.count, id: \.self) { idx in
                        Circle()
                            .fill(idx == safeIndex ? Color.white : Color.white.opacity(0.45))
                            .frame(width: idx == safeIndex ? 5 : 4, height: idx == safeIndex ? 5 : 4)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.black.opacity(0.28), in: Capsule())
                .padding(.bottom, 7)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if saving {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text("正在保存…")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(8)
                .zIndex(6)
            }
        }
        .padding(.leading, first.outgoing ? stackSidePadding : 0)
        .padding(.trailing, first.outgoing ? 0 : stackSidePadding)
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.teal.opacity(0.75), lineWidth: 1.5)
                    .frame(width: 168, height: 214)
                    .frame(maxWidth: .infinity, alignment: first.outgoing ? .trailing : .leading)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isHorizontalDragging else { return }
            onOpenMessage(activeMessage)
        }
        .simultaneousGesture(swipeGesture)
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button {
                onOpenMessage(activeMessage)
            } label: {
                Label(activeIsVideo ? "播放当前视频" : "查看当前图片", systemImage: activeIsVideo ? "play.circle" : "eye")
            }
            Button {
                onExpand()
            } label: {
                Label("展开全部（\(displayCount) 项）", systemImage: "rectangle.expand.vertical")
            }
            if !photoTargets.isEmpty {
                Button {
                    onSaveTargets(photoTargets)
                } label: {
                    Label("保存全部图片到相册（\(photoTargets.count) 张）", systemImage: "square.and.arrow.down.on.square")
                }
                .disabled(saving)
            }
            if canSend && !activeMessage.isLocal {
                Button {
                    onQuote(activeMessage)
                } label: {
                    Label("引用当前消息", systemImage: "quote.bubble")
                }
            }
        }

        HStack(alignment: .top, spacing: 8) {
            if first.outgoing { Spacer(minLength: 24) }
            if !first.outgoing, let avatarChat {
                Avatar(
                    chat: avatarChat,
                    size: 34,
                    store: store,
                    workspace: workspace,
                    room: roomID
                )
                .contentShape(Rectangle())
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { value in
                    guard canView, scenePhase == .active else { return }
                    switch value {
                    case .first: onPat?()
                    case .second: onTapAvatar?()
                    }
                })
                .accessibilityHidden(true)
            }
            VStack(alignment: first.outgoing ? .trailing : .leading, spacing: 4) {
                if let senderName {
                    Text(senderName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .center, spacing: 10) {
                    if first.outgoing {
                        expandPill
                        stackDeck
                    } else {
                        stackDeck
                        expandPill
                    }
                }
                if let workspace, canView, !first.outgoing {
                    ForEach(cards, id: \.message.key) { item in
                        if item.message.attachedImage != nil {
                            AutomaticMediaActivitySection(key: item.message.key, workspace: workspace, store: store)
                        }
                    }
                }
                Text(first.date, format: .dateTime.hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if first.outgoing, let avatarChat {
                Avatar(
                    chat: avatarChat,
                    size: 34,
                    store: store,
                    workspace: workspace,
                    room: roomID
                )
                .onTapGesture(count: 2) { onPat?() }
                .accessibilityHidden(true)
            }
            if !first.outgoing { Spacer(minLength: 24) }
        }
        .onChange(of: messages.count) { _, newCount in
            if currentIndex >= newCount {
                currentIndex = max(0, newCount - 1)
            }
        }
        .task(id: "\(groupID)|\(safeIndex)|\(canView)") {
            guard canView, scenePhase == .active, let workspace else { return }
            let end = min(messages.count, safeIndex + 3)
            for idx in safeIndex..<end {
                workspace.prefetchVisibleHistoryMedia(messages[idx].key, reader: prefetchReader, in: store)
            }
        }
        .onDisappear {
            workspace?.withdrawVisibleHistoryMedia(reader: prefetchReader, in: store)
        }
    }
}

@MainActor
private struct ImageGroupCardView: View {
    let message: ChatMessage
    let store: DemoStore
    let workspace: NativeWorkspace?
    let canView: Bool
    var isActive: Bool = true
    var maskAlpha: Double = 0

    @Environment(\.scenePhase) private var scene
    @State private var sentPicture: PicturePresentation?
    @State private var retryReader = UUID()

    private var sentRef: SentMediaReference? {
        guard scene == .active, canView else { return nil }
        let ref = store.sentMediaReference(for: message, cachedOnly: true)
        return ref?.kind == .picture ? ref : nil
    }

    private var isVideo: Bool {
        if message.attachedVideo != nil { return true }
        return store.sentMediaReference(for: message, cachedOnly: true)?.kind == .video
    }

    var body: some View {
        let cachedPic = workspace?.cachedConversationPicture(message.key, in: store, cachedOnly: true)
        let videoPoster = isVideo ? workspace?.cachedVideoPoster(message.key, in: store, cachedOnly: true) : nil
        let activity = workspace?.automaticMediaActivity.rows(for: message.key).first {
            if isVideo {
                if case .movie = $0.id.kind { return true }
                return $0.id.kind == .moviePoster
            }
            return $0.id.isPicturePreview
        }
        let isLoading = activity.map {
            switch $0.phase {
            case .fetching, .receiving, .verifying: return true
            case .unavailable, .connectionLimit: return false
            }
        } ?? false
        let progress: Double? = activity.flatMap {
            if case .receiving(let bytes, let total) = $0.phase, total > 0 {
                return min(1, Double(bytes) / Double(total))
            }
            return nil
        }
        let failed = activity?.phase == .unavailable

        ZStack {
            Color(.secondarySystemBackground)
            if let poster = videoPoster {
                Image(decorative: poster, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if let frame = (cachedPic ?? sentPicture)?.images.first {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if isVideo {
                Image(systemName: "video.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            } else if failed && isActive {
                Button {
                    guard scene == .active else { return }
                    _ = workspace?.retryPicturePreview(message.key, reader: retryReader, in: store)
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.title2)
                        Text("点击重试")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else if let progress, progress > 0 {
                ZStack {
                    Circle()
                        .stroke(.secondary.opacity(0.25), lineWidth: 3)
                        .frame(width: 30, height: 30)
                    Circle()
                        .trim(from: 0, to: CGFloat(progress))
                        .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 30, height: 30)
                        .rotationEffect(.degrees(-90))
                }
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            if isVideo {
                WeChatSightPlayIcon(isLoading: isLoading, progress: progress, failed: failed)
                if let duration = message.attachedVideo?.durationLabel {
                    VStack {
                        Spacer()
                        ZStack(alignment: .bottomTrailing) {
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.58)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 28)
                            Text(duration)
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.bottom, 6)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            if maskAlpha > 0 {
                Color.black.opacity(maskAlpha)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 168, height: 214)
        .clipped()
        .task(id: sentRef?.id) {
            if !canView {
                sentPicture = nil
                return
            }
            guard cachedPic == nil, let ref = sentRef, sentPicture == nil else { return }
            let data = await AccountMediaCache.shared.load(
                ref.slot(),
                format: "picture",
                maximum: OutgoingPicture.maxBytes
            )
            guard !Task.isCancelled, let data else { return }
            sentPicture = await sentPictureThumbnail(data)
        }
        .onDisappear {
            workspace?.withdrawVisibleHistoryMedia(reader: retryReader, in: store)
        }
    }
}

private struct EditingPictureTarget: Identifiable {
    let index: Int
    var id: Int { index }
}

private struct PencilKitCanvasRepresentable: UIViewRepresentable {
    @Binding var canvasView: PKCanvasView
    @Binding var isMosaicTool: Bool

    func makeUIView(context: Context) -> PKCanvasView {
        canvasView.backgroundColor = .clear
        canvasView.isOpaque = false
        canvasView.drawingPolicy = .anyInput
        updateTool(canvasView)
        return canvasView
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {
        updateTool(uiView)
    }

    private func updateTool(_ view: PKCanvasView) {
        if isMosaicTool {
            view.tool = PKInkingTool(.marker, color: UIColor.systemGray.withAlphaComponent(0.65), width: 26)
        } else {
            view.tool = PKInkingTool(.pen, color: UIColor.systemRed, width: 6)
        }
    }
}

@MainActor
private struct PreSendImageEditorSheet: View {
    let jpegData: Data
    let onSave: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var baseImage: UIImage?
    @State private var canvasView = PKCanvasView()
    @State private var isMosaicMode = false
    @State private var applyGlobalMosaic = false
    @State private var cropSquare = false
    @State private var rotationTurns = 0
    @State private var captionText = ""
    @State private var showCaptionPrompt = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if let rendered = processedPreviewImage() {
                    ZStack {
                        Image(uiImage: rendered)
                            .resizable()
                            .scaledToFit()
                            .overlay {
                                PencilKitCanvasRepresentable(canvasView: $canvasView, isMosaicTool: $isMosaicMode)
                            }
                            .overlay(alignment: .bottom) {
                                if !captionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(captionText)
                                        .font(.headline.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                                        .padding(.bottom, 16)
                                }
                            }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        Button {
                            isMosaicMode = false
                        } label: {
                            Label(AppLanguage.text("画笔"), systemImage: "pencil.tip")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isMosaicMode ? .gray : .red)

                        Button {
                            isMosaicMode.toggle()
                        } label: {
                            Label(AppLanguage.text("涂抹遮挡"), systemImage: "checkerboard.rectangle")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isMosaicMode ? .teal : .gray)

                        Button {
                            applyGlobalMosaic.toggle()
                        } label: {
                            Label(AppLanguage.text(applyGlobalMosaic ? "取消马赛克" : "马赛克滤镜"), systemImage: "square.grid.3x3.fill")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            rotationTurns = (rotationTurns + 1) % 4
                        } label: {
                            Label(AppLanguage.text("旋转 90°"), systemImage: "rotate.right")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            cropSquare.toggle()
                        } label: {
                            Label(AppLanguage.text(cropSquare ? "原比例" : "1:1 裁剪"), systemImage: "crop")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            showCaptionPrompt = true
                        } label: {
                            Label(AppLanguage.text("文字标注"), systemImage: "textformat")
                        }
                        .buttonStyle(.bordered)

                        Button(AppLanguage.text("清空笔迹"), role: .destructive) {
                            canvasView.drawing = PKDrawing()
                            captionText = ""
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal)
                }
                .padding(.bottom, 10)
            }
            .navigationTitle(AppLanguage.text("编辑图片"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("完成")) {
                        if let out = exportEditedJPEG() {
                            onSave(out)
                        }
                        dismiss()
                    }
                }
            }
            .alert(AppLanguage.text("添加文字标注"), isPresented: $showCaptionPrompt) {
                TextField(AppLanguage.text("输入图片说明文字"), text: $captionText)
                Button(AppLanguage.text("确定"), role: .cancel) {}
            }
            .task {
                baseImage = UIImage(data: jpegData)
            }
        }
    }

    private func processedPreviewImage() -> UIImage? {
        guard var img = baseImage else { return nil }
        if rotationTurns > 0, let cg = img.cgImage {
            let orient: UIImage.Orientation = switch rotationTurns {
            case 1: .right
            case 2: .down
            case 3: .left
            default: .up
            }
            img = UIImage(cgImage: cg, scale: img.scale, orientation: orient)
        }
        if cropSquare {
            let side = min(img.size.width, img.size.height)
            let rect = CGRect(
                x: (img.size.width - side) / 2,
                y: (img.size.height - side) / 2,
                width: side,
                height: side
            )
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
            img = renderer.image { _ in
                img.draw(at: CGPoint(x: -rect.origin.x, y: -rect.origin.y))
            }
        }
        if applyGlobalMosaic, let ci = CIImage(image: img) {
            let filter = CIFilter.pixellate()
            filter.inputImage = ci
            filter.scale = Float(max(12, img.size.width / 32))
            let ctx = CIContext()
            if let out = filter.outputImage, let cg = ctx.createCGImage(out, from: ci.extent) {
                img = UIImage(cgImage: cg)
            }
        }
        return img
    }

    private func exportEditedJPEG() -> Data? {
        guard let img = processedPreviewImage() else { return nil }
        let size = img.size
        let renderer = UIGraphicsImageRenderer(size: size)
        let finalImg = renderer.image { _ in
            img.draw(in: CGRect(origin: .zero, size: size))
            let canvasBounds = canvasView.bounds.size
            if canvasBounds.width > 0 && canvasBounds.height > 0 {
                let drawingImg = canvasView.drawing.image(from: canvasView.bounds, scale: img.scale)
                drawingImg.draw(in: CGRect(origin: .zero, size: size))
            }
            let cleanCaption = captionText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCaption.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.boldSystemFont(ofSize: max(20, size.width * 0.045)),
                    .foregroundColor: UIColor.white,
                    .backgroundColor: UIColor.black.withAlphaComponent(0.55),
                ]
                let ns = cleanCaption as NSString
                let textSize = ns.size(withAttributes: attrs)
                ns.draw(
                    at: CGPoint(x: (size.width - textSize.width) / 2, y: size.height - textSize.height - 24),
                    withAttributes: attrs
                )
            }
        }
        return finalImg.jpegData(compressionQuality: 0.85)
    }
}

private enum ConversationSearchCategory: String, CaseIterable, Identifiable {
    case all, media, file, link, voice, payment
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return AppLanguage.text("全部")
        case .media: return AppLanguage.text("图片/视频")
        case .file: return AppLanguage.text("文件")
        case .link: return AppLanguage.text("链接")
        case .voice: return AppLanguage.text("语音")
        case .payment: return AppLanguage.text("红包/转账")
        }
    }
}

@MainActor
private struct ConversationMultiSearchSheet: View {
    let chat: Chat
    let messages: [ChatMessage]
    let store: DemoStore
    let onJumpToMessage: (MessageKey) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var keyword = ""
    @State private var category: ConversationSearchCategory = .all
    @State private var filterByDate = false
    @State private var selectedDate = Date()
    @State private var selectedSender = ""
    @State private var showDateControls = false
    @State private var results: [ChatMessage] = []
    @State private var totalMatchCount = 0
    @State private var availableDays: [Date] = []
    @State private var senderIDs: [String] = []
    @State private var searching = false
    @State private var dictation = VoiceDictationController()

    private struct SearchCriteria: Equatable {
        let keyword: String
        let category: ConversationSearchCategory
        let filterByDate: Bool
        let selectedDay: Date?
        let selectedSender: String
        let revision: UUID
    }

    private var criteria: SearchCriteria {
        SearchCriteria(
            keyword: keyword.trimmingCharacters(in: .whitespacesAndNewlines),
            category: category,
            filterByDate: filterByDate,
            selectedDay: filterByDate ? Calendar.current.startOfDay(for: selectedDate) : nil,
            selectedSender: selectedSender,
            revision: store.inboxSearchRevision
        )
    }

    private var senderNamesByID: [String: String] {
        var map: [String: String] = [:]
        if let contacts = store.snapshot.directory?.contacts {
            for (id, profile) in contacts {
                if let remark = profile.remark?.trimmingCharacters(in: .whitespacesAndNewlines), !remark.isEmpty {
                    map[id] = remark
                } else if !profile.displayName.isEmpty && profile.displayName != id {
                    map[id] = profile.displayName
                } else if let nick = profile.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
                    map[id] = nick
                }
            }
        }
        if let roster = store.roster(for: chat.id) {
            for member in roster.members {
                let hasRemark = store.snapshot.directory?.contacts[member.id]?.remark?
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                if hasRemark { continue }
                if !member.displayName.isEmpty && member.displayName != member.id {
                    map[member.id] = member.displayName
                } else if let nick = member.nickname?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !nick.isEmpty, map[member.id] == nil {
                    map[member.id] = nick
                }
            }
        }
        for known in store.chats where !known.title.isEmpty && known.title != known.id {
            if map[known.id] == nil {
                map[known.id] = known.title
            }
        }
        return map
    }

    private func senderKey(for message: ChatMessage, ownAccount: String) -> String {
        if message.outgoing { return "__self__" }
        if let id = message.groupSenderID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return id == ownAccount ? "__self__" : id
        }
        return "__peer__"
    }

    private func displaySenderName(forKey key: String, lookup: [String: String]) -> String {
        if key == "__self__" { return AppLanguage.text("我") }
        if key == "__peer__" { return store.currentTitle(chat) }
        if let resolved = lookup[key], !resolved.isEmpty { return resolved }
        return key.hasPrefix("wxid_") ? AppLanguage.text("群成员") : key
    }

    private func displaySenderName(for message: ChatMessage, lookup: [String: String]) -> String {
        if message.outgoing { return AppLanguage.text("我") }
        if let verified = store.verifiedSender(message)?.displayName, !verified.isEmpty {
            return verified
        }
        let key = senderKey(for: message, ownAccount: store.snapshot.account)
        return displaySenderName(forKey: key, lookup: lookup)
    }

    private var senderOptions: [(id: String, name: String)] {
        let lookup = senderNamesByID
        return senderIDs.map { id in
            (id: id, name: displaySenderName(forKey: id, lookup: lookup))
        }
    }

    var body: some View {
        let lookup = senderNamesByID
        NavigationStack {
            List {
                Section(AppLanguage.text("筛选条件")) {
                    HStack(spacing: 8) {
                        TextField(AppLanguage.text("输入关键词"), text: $keyword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Button {
                            if dictation.isRecording {
                                dictation.stopDictation()
                            } else {
                                Task {
                                    await dictation.startDictation(localeIdentifier: dictation.selectedLocaleIdentifier) { text in
                                        keyword = text
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: dictation.isRecording ? "stop.circle.fill" : "mic.fill")
                                .font(.title3)
                                .foregroundStyle(dictation.isRecording ? .red : .teal)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AppLanguage.text("语音听写搜索关键词"))
                    }
                    if dictation.isRecording {
                        HStack(spacing: 8) {
                            Image(systemName: "waveform")
                                .foregroundStyle(.red)
                            Text(AppLanguage.text("正在听写关键词…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(dictation.selectedLocaleIdentifier == "zh-CN" ? "中文" : "EN") {
                                let next = dictation.selectedLocaleIdentifier == "zh-CN" ? "en-US" : "zh-CN"
                                Task {
                                    await dictation.startDictation(localeIdentifier: next) { text in
                                        keyword = text
                                    }
                                }
                            }
                            .font(.caption2)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    if let dictationError = dictation.errorMessage {
                        Text(dictationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(ConversationSearchCategory.allCases) { cat in
                                let isSelected = (category == cat)
                                Button {
                                    category = cat
                                } label: {
                                    Text(cat.title)
                                        .font(.caption)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(isSelected ? .teal : .gray.opacity(0.35))
                            }
                        }
                    }
                    DisclosureGroup(isExpanded: $showDateControls) {
                        Toggle(AppLanguage.text("按日期筛选"), isOn: $filterByDate)
                        if !availableDays.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    Button {
                                        filterByDate = false
                                    } label: {
                                        Text(AppLanguage.text("全部日期"))
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(!filterByDate ? .teal : .gray.opacity(0.35))

                                    ForEach(availableDays.prefix(60), id: \.self) { day in
                                        let isDaySelected = filterByDate && Calendar.current.isDate(day, inSameDayAs: selectedDate)
                                        Button {
                                            selectedDate = day
                                            filterByDate = true
                                        } label: {
                                            Text(dayPillLabel(day))
                                                .font(.caption)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(isDaySelected ? .teal : .gray.opacity(0.35))
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        if filterByDate {
                            DatePicker(AppLanguage.text("选择日期"), selection: $selectedDate, displayedComponents: .date)
                        }
                    } label: {
                        HStack {
                            Text(AppLanguage.text("按日期"))
                            Spacer()
                            if filterByDate {
                                Text(dayPillLabel(selectedDate))
                                    .font(.caption)
                                    .foregroundStyle(.teal)
                            } else {
                                Text(AppLanguage.text("全部"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if chat.group && !senderOptions.isEmpty {
                        Picker(AppLanguage.text("按群成员"), selection: $selectedSender) {
                            Text(AppLanguage.text("全部成员")).tag("")
                            ForEach(senderOptions, id: \.id) { option in
                                Text(option.name).tag(option.id)
                            }
                        }
                    }
                }

                Section {
                    if searching && results.isEmpty {
                        ProgressView(AppLanguage.text("正在搜索全部本地记录…"))
                    } else if results.isEmpty {
                        ContentUnavailableView(AppLanguage.text("无匹配记录"), systemImage: "magnifyingglass")
                    } else {
                        ForEach(results, id: \.key) { m in
                            Button {
                                onJumpToMessage(m.key)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(displaySenderName(for: m, lookup: lookup))
                                            .font(.caption.bold())
                                            .foregroundStyle(.teal)
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: TimeInterval(m.timestamp)),
                                             format: .dateTime.year().month().day().hour().minute())
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(store.displayBody(m))
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    HStack {
                        Text("\(AppLanguage.text("匹配记录")) (\(totalMatchCount))")
                        if searching && !results.isEmpty {
                            Spacer()
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }
            .navigationTitle(AppLanguage.text("查找聊天内容"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("关闭")) { dismiss() }
                }
            }
            .task(id: criteria) {
                await runSearch(for: criteria)
            }
            .onDisappear {
                dictation.stopDictation()
            }
        }
    }

    private func dayPillLabel(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return AppLanguage.text("今天") }
        if cal.isDateInYesterday(day) { return AppLanguage.text("昨天") }
        if cal.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.formatted(.dateTime.month().day())
        }
        return day.formatted(.dateTime.year().month().day())
    }

    private struct SearchOutput: Sendable {
        let matches: [ChatMessage]
        let totalCount: Int
        let days: [Date]
        let senders: [String]
    }

    private func runSearch(for current: SearchCriteria) async {
        searching = true
        defer { searching = false }

        let threadID = chat.id
        let isGroup = chat.group
        let account = store.snapshot.account
        let generation = store.historyStorageRevision
        let usesSQLite = store.usesIndexedHistory
        let fallbackMessages = messages
        let qLower = current.keyword.lowercased()
        let selectedCategory = current.category
        let filterByDate = current.filterByDate
        let selectedDay = current.selectedDay
        let selectedSender = current.selectedSender
        let needMetadata = availableDays.isEmpty || (isGroup && senderIDs.isEmpty)

        let output = await store.readInboxInBackground(revision: current.revision, permitted: { true }) { reader -> SearchOutput in
            let cal = Calendar.current
            var seenKeys = Set<MessageKey>()
            var matched: [ChatMessage] = []
            var totalCount = 0
            var daySet = Set<Date>()
            var senderList: [String] = []
            var seenSenders = Set<String>()

            func matches(_ m: ChatMessage) -> Bool {
                guard m.threadID == threadID, !reader.isRecalled(m.serviceKey) else { return false }
                let day = cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(m.timestamp)))
                daySet.insert(day)
                if isGroup {
                    let sKey: String
                    if m.outgoing {
                        sKey = "__self__"
                    } else if let gid = m.groupSenderID?.trimmingCharacters(in: .whitespacesAndNewlines), !gid.isEmpty {
                        sKey = gid == account ? "__self__" : gid
                    } else {
                        sKey = "__peer__"
                    }
                    if seenSenders.insert(sKey).inserted {
                        senderList.append(sKey)
                    }
                    if !selectedSender.isEmpty && sKey != selectedSender {
                        return false
                    }
                }
                if filterByDate, let selectedDay, !cal.isDate(day, inSameDayAs: selectedDay) {
                    return false
                }
                switch selectedCategory {
                case .all: break
                case .media:
                    if m.attachedImage == nil && m.attachedVideo == nil { return false }
                case .file:
                    if m.attachedFile == nil { return false }
                case .link:
                    if m.attachedLink == nil { return false }
                case .voice:
                    if m.attachedVoice == nil { return false }
                case .payment:
                    if m.applicationMessage?.paymentCard == nil { return false }
                }
                if !qLower.isEmpty {
                    let bodyText = reader.displayBody(m).lowercased()
                    let fname = m.attachedFile?.name.lowercased() ?? ""
                    let ltitle = m.attachedLink?.title?.lowercased() ?? ""
                    let lsummary = m.attachedLink?.summary?.lowercased() ?? ""
                    let locName = m.attachedLocation?.name?.lowercased() ?? ""
                    let locAddr = m.attachedLocation?.address?.lowercased() ?? ""
                    if !bodyText.contains(qLower)
                        && !fname.contains(qLower)
                        && !ltitle.contains(qLower)
                        && !lsummary.contains(qLower)
                        && !locName.contains(qLower)
                        && !locAddr.contains(qLower) {
                        return false
                    }
                }
                return true
            }

            func consider(_ m: ChatMessage) {
                guard seenKeys.insert(m.key).inserted else { return }
                if matches(m) {
                    totalCount += 1
                    if matched.count < 200 {
                        matched.append(m)
                    } else if DemoStore.messageBefore(matched[matched.count - 1], m) {
                        matched.append(m)
                        matched.sort { !DemoStore.messageBefore($0, $1) }
                        if matched.count > 200 { matched.removeLast() }
                    }
                }
            }

            var loadedFromSQLite = false
            if usesSQLite, let generation, let database = try? SQLiteInbox.appSupport(for: account) {
                if !current.keyword.isEmpty {
                    do {
                        try database.scanSearchMatches(current.keyword, account: account, generation: generation,
                                                       includes: { $0 == threadID }) { msg in
                            consider(msg)
                        }
                        loadedFromSQLite = true
                    } catch {
                        loadedFromSQLite = false
                    }
                }
                if !loadedFromSQLite {
                    do {
                        try database.scanVisible(account: account, generation: generation,
                                                 includes: { $0 == threadID }) { msg in
                            consider(msg)
                        }
                        loadedFromSQLite = true
                    } catch {
                        loadedFromSQLite = false
                    }
                } else if needMetadata {
                    // Populate full day pills & member filter from visible history once
                    try? database.scanVisible(account: account, generation: generation,
                                              includes: { $0 == threadID }) { msg in
                        guard !reader.isRecalled(msg.serviceKey) else { return }
                        daySet.insert(cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(msg.timestamp))))
                        if isGroup {
                            let sKey: String
                            if msg.outgoing {
                                sKey = "__self__"
                            } else if let gid = msg.groupSenderID?.trimmingCharacters(in: .whitespacesAndNewlines), !gid.isEmpty {
                                sKey = gid == account ? "__self__" : gid
                            } else {
                                sKey = "__peer__"
                            }
                            if seenSenders.insert(sKey).inserted {
                                senderList.append(sKey)
                            }
                        }
                    }
                }
            }

            if !loadedFromSQLite {
                for msg in reader.snapshot.messages {
                    if Task.isCancelled { break }
                    consider(msg)
                }
            }
            for msg in fallbackMessages {
                if Task.isCancelled { break }
                consider(msg)
            }

            matched.sort { !DemoStore.messageBefore($0, $1) }
            let sortedDays = daySet.sorted(by: >)
            return SearchOutput(matches: matched, totalCount: totalCount, days: sortedDays, senders: senderList)
        }

        guard !Task.isCancelled, let output else { return }
        results = output.matches
        totalMatchCount = output.totalCount
        if !output.days.isEmpty {
            availableDays = output.days
        }
        if !output.senders.isEmpty {
            senderIDs = output.senders
        }
    }
}

@MainActor
private struct MessageRemindPickerSheet: View {
    let message: ChatMessage
    let chatID: String
    let workspace: NativeWorkspace?
    let store: DemoStore
    let onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var customDate = Date().addingTimeInterval(3600)
    @State private var saving = false
    @State private var showScheduleCenter = false

    var body: some View {
        NavigationStack {
            Form {
                Section(AppLanguage.text("消息内容")) {
                    Text(store.displayBody(message))
                        .font(.subheadline)
                        .lineLimit(4)
                }

                Section(AppLanguage.text("快速提醒")) {
                    Button(AppLanguage.text("15 分钟后提醒")) {
                        Task { await scheduleRemind(at: Date().addingTimeInterval(15 * 60)) }
                    }
                    Button(AppLanguage.text("1 小时后提醒")) {
                        Task { await scheduleRemind(at: Date().addingTimeInterval(60 * 60)) }
                    }
                    Button(AppLanguage.text("3 小时后提醒")) {
                        Task { await scheduleRemind(at: Date().addingTimeInterval(3 * 3600)) }
                    }
                    Button(AppLanguage.text("明天上午 9:00")) {
                        let cal = Calendar.current
                        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
                        let target = cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
                        Task { await scheduleRemind(at: target) }
                    }
                }

                Section(AppLanguage.text("自定义时间")) {
                    DatePicker(AppLanguage.text("提醒时间"), selection: $customDate, in: Date()...)
                    Button(AppLanguage.text("设置提醒")) {
                        Task { await scheduleRemind(at: customDate) }
                    }
                    .disabled(saving)
                }

                Section(AppLanguage.text("系统日历与日程中心")) {
                    Button {
                        showScheduleCenter = true
                    } label: {
                        Label(AppLanguage.text("打开日程中心 / 添加到系统日历"), systemImage: "calendar.badge.plus")
                    }
                }
            }
            .navigationTitle(AppLanguage.text("稍后提醒"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLanguage.text("取消")) { dismiss() }
                }
            }
            .sheet(isPresented: $showScheduleCenter) {
                ScheduleRemindersCenterSheet(
                    workspace: workspace,
                    peer: chatID,
                    initialTitle: String(store.displayBody(message).prefix(60))
                )
            }
        }
    }

    private func scheduleRemind(at date: Date) async {
        saving = true
        defer { saving = false }
        let body = store.displayBody(message)
        let content = UNMutableNotificationContent()
        content.title = AppLanguage.text("微信消息提醒")
        content.body = body.isEmpty ? AppLanguage.text("你有一条待处理消息") : body
        content.sound = .default
        let interval = max(5, date.timeIntervalSinceNow)
        let req = UNNotificationRequest(
            identifier: "xm_remind_\(UUID().uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
        )
        try? await UNUserNotificationCenter.current().add(req)

        if let workspace, workspace.phase == .connected {
            _ = await workspace.callMobileFeature("msg_remind_action", params: [
                "op": "set",
                "chat_name": chatID,
                "title": String(body.prefix(40)),
                "desc": body,
                "trigger_time": UInt32(date.timeIntervalSince1970),
                "new_msg_id": UInt64(message.overwriteNewMsgId ?? message.id) ?? 0,
            ])
        }
        onDone(AppLanguage.text("已设置提醒，将在指定时间推送本地通知"))
        dismiss()
    }
}


private struct PinnedMessageBanner: View {
    let items: [ChatRoomTopMsgItem]
    let name: (ChatRoomTopMsgItem) -> String
    let onTap: () -> Void

    var body: some View {
        if let first = items.first {
            Button(action: onTap) {
                HStack(spacing: 8) {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("\(name(first))：\(first.summary)")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if items.count > 1 {
                        Text("\(items.count)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange))
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLanguage.text("群置顶消息"))
        }
    }
}

private struct PinnedMessagesSheet: View {
    let roomID: String
    let native: NativeWorkspace?
    @Binding var items: [ChatRoomTopMsgItem]
    let name: (ChatRoomTopMsgItem) -> String

    @Environment(\.dismiss) private var dismiss
    @State private var errorText: String?
    @State private var removingID: String?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    ContentUnavailableView(AppLanguage.text("暂无置顶消息"), systemImage: "pin.slash")
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(name(item)).font(.caption).foregroundStyle(.secondary)
                        Text(item.summary).font(.body).lineLimit(4)
                        Button(role: .destructive) {
                            Task { await remove(item) }
                        } label: {
                            Label(AppLanguage.text("移除置顶"), systemImage: "pin.slash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(removingID != nil)
                    }
                    .padding(.vertical, 2)
                }
                if let errorText {
                    Text(errorText).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle(AppLanguage.text("群置顶消息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLanguage.text("完成")) { dismiss() }
                }
            }
        }
    }

    private func remove(_ item: ChatRoomTopMsgItem) async {
        guard let native else { return }
        removingID = item.id
        errorText = nil
        defer { removingID = nil }
        let res = await native.callMobileFeature("chatroom_top_msg", params: [
            "room": roomID,
            "pin": false,
            "new_msg_id": item.newMsgId,
            "msg_type": item.msgType,
            "summary": item.summary,
            "sender": item.sender,
            "create_time": item.createTime,
            "msg_str_id": "\(item.newMsgId)",
            "client_buf_base64": item.clientBufBase64 ?? "",
        ])
        switch res {
        case .success:
            items.removeAll { $0.id == item.id }
        case .failure(let err):
            errorText = err.message
        }
    }
}

@MainActor
private final class WeRunLegacyCardBackfillCache {
    struct Entry {
        let key: String
        let fetchedAt: Date
        let ranks: [WeRunRankItem]
        let profile: WeRunUserProfilePayload?
        let history: [WeRunHistoryDayPayload]
    }

    static let shared = WeRunLegacyCardBackfillCache()
    private static let cacheTTL: TimeInterval = 60
    private static let maxCachedEntries = 64

    private var cached: [String: Entry] = [:]
    private var inFlightTasks: [String: Task<Entry, Never>] = [:]

    private func pruneCache(now: Date = Date()) {
        cached = cached.filter { now.timeIntervalSince($0.value.fetchedAt) < Self.cacheTTL }
        if cached.count > Self.maxCachedEntries {
            let overflow = cached.count - Self.maxCachedEntries
            let oldestKeys = cached
                .sorted { $0.value.fetchedAt < $1.value.fetchedAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                cached.removeValue(forKey: key)
            }
        }
    }

    func fetch(workspace: NativeWorkspace, ownAccount: String, rankId: String? = nil) async -> Entry {
        let cleanRankId = rankId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRankId = (cleanRankId?.isEmpty == false) ? cleanRankId : nil
        let cacheKey = "\(ownAccount)::\(normalizedRankId ?? "latest")"
        let now = Date()
        pruneCache(now: now)
        if let entry = cached[cacheKey], now.timeIntervalSince(entry.fetchedAt) < Self.cacheTTL {
            return entry
        }
        if let task = inFlightTasks[cacheKey] {
            return await task.value
        }
        let includeProfile = normalizedRankId == nil
        let task = Task<Entry, Never> { @MainActor in
            var ranks: [WeRunRankItem] = []
            var params: [String: Any] = [:]
            if let normalizedRankId {
                params["rank_id"] = normalizedRankId
            }
            if case .success(let rankReply) = await workspace.callMobileFeature("werun_rank", params: params) {
                ranks = rankReply.werunRank ?? []
            }
            var profile: WeRunUserProfilePayload? = nil
            var history: [WeRunHistoryDayPayload] = []
            if includeProfile, !ownAccount.isEmpty {
                if case .success(let profileReply) = await workspace.callMobileFeature(
                    "werun_profile",
                    params: ["username": ownAccount]
                ) {
                    profile = profileReply.werunProfile
                }
                if case .success(let histReply) = await workspace.callMobileFeature(
                    "werun_ext_action",
                    params: ["op": "history", "username": ownAccount]
                ) {
                    history = histReply.werunExt?.history ?? []
                }
            }
            return Entry(key: cacheKey, fetchedAt: Date(), ranks: ranks, profile: profile, history: history)
        }
        inFlightTasks[cacheKey] = task
        let entry = await task.value
        inFlightTasks.removeValue(forKey: cacheKey)
        if !entry.ranks.isEmpty || entry.profile != nil || !entry.history.isEmpty {
            let storeTime = Date()
            pruneCache(now: storeTime)
            if cached.count >= Self.maxCachedEntries,
               cached[cacheKey] == nil,
               let oldestKey = cached.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                cached.removeValue(forKey: oldestKey)
            }
            cached[cacheKey] = entry
        }
        return entry
    }
}

private func extractWeRunRankNumber(from rankDesc: String) -> String? {
    let trimmed = rankDesc.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.contains("冠军") {
        return "1"
    }
    var digits = ""
    for ch in trimmed {
        if ch.isASCII && ch.isNumber {
            digits.append(ch)
        } else if !digits.isEmpty {
            break
        }
    }
    if let val = Int(digits), val > 0 {
        return "\(val)"
    }
    return nil
}

@MainActor
private struct WeRunRankCardBubbleView: View {
    let card: WeRunRankCardProjection
    let messageTimestamp: TimeInterval
    let store: DemoStore
    let workspace: NativeWorkspace?

    @State private var backfilledRank: String?
    @State private var backfilledScore: String?
    @State private var backfilledChampionUsername: String?
    @State private var backfilledChampionNickname: String?

    private let weRunGreen = Color(red: 0.03, green: 0.76, blue: 0.38)

    private var effectiveRankDisplay: String {
        !card.rankDisplay.isEmpty ? card.rankDisplay : (backfilledRank ?? "")
    }

    private var effectiveScoreDisplay: String {
        !card.scoreDisplay.isEmpty ? card.scoreDisplay : (backfilledScore ?? "")
    }

    private var effectiveChampionUsername: String? {
        if let user = card.championUsername, !user.isEmpty { return user }
        if let backfilled = backfilledChampionUsername, !backfilled.isEmpty { return backfilled }
        return nil
    }

    private var resolvedChampionDisplayName: String? {
        if let champUser = effectiveChampionUsername, !champUser.isEmpty {
            if store.isSelfAccount(champUser) {
                if let own = workspace?.ownNickname?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !own.isEmpty {
                    return own
                }
                return AppLanguage.text("我")
            }
            if let cached = store.snapshot.directory?.contacts[champUser]?.preferredName,
               !cached.isEmpty, cached != champUser {
                return cached
            }
            if let summaryTitle = store.chatSummary(for: champUser)?.title,
               !summaryTitle.isEmpty, summaryTitle != champUser {
                return summaryTitle
            }
        }
        if let nick = card.championNickname, !nick.isEmpty,
           nick != effectiveChampionUsername {
            return nick
        }
        if let nick = backfilledChampionNickname, !nick.isEmpty,
           nick != effectiveChampionUsername {
            return nick
        }
        return nil
    }

    private func formattedChampionText(_ championTitle: String) -> String {
        if let name = resolvedChampionDisplayName, !name.isEmpty,
           !championTitle.contains(name) {
            return "\(name) \(championTitle)"
        }
        return championTitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(effectiveRankDisplay.isEmpty ? "-" : effectiveRankDisplay)
                        .font(.system(size: 38, weight: .regular, design: .rounded).monospacedDigit())
                        .foregroundStyle(weRunGreen)
                    Text(card.rankTitle.isEmpty ? AppLanguage.text("名次") : card.rankTitle)
                        .font(.caption)
                        .foregroundStyle(weRunGreen)
                }

                Spacer(minLength: 16)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(effectiveScoreDisplay.isEmpty ? "0" : effectiveScoreDisplay)
                        .font(.system(size: 32, weight: .regular, design: .rounded).monospacedDigit())
                        .foregroundStyle(weRunGreen)
                    Text(card.scoreTitle.isEmpty ? AppLanguage.text("步数") : card.scoreTitle)
                        .font(.caption)
                        .foregroundStyle(weRunGreen)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 18)
            .padding(.vertical, 20)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )

            let championLine = (card.championTitle?.isEmpty == false)
                ? card.championTitle
                : (effectiveChampionUsername != nil ? AppLanguage.text("夺得排行榜冠军") : nil)
            if let championTitle = championLine, !championTitle.isEmpty {
                HStack(spacing: 8) {
                    championAvatar
                    Text(formattedChampionText(championTitle))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 6)
        .task(id: effectiveChampionUsername) {
            guard let champUser = effectiveChampionUsername, !champUser.isEmpty,
                  !store.isSelfAccount(champUser),
                  let workspace, workspace.phase == .connected else { return }
            let known = store.snapshot.directory?.contacts[champUser]
            if known == nil || known?.preferredName == champUser {
                let proxy = store.chatSummary(for: champUser)
                    ?? Chat(id: champUser, title: champUser, symbol: "person.fill", tint: 0, group: false)
                workspace.prioritizeContactName(proxy, in: store)
                _ = await workspace.refreshContact(champUser)
            }
        }
        .task(id: "\(messageTimestamp)-\(card.rankId ?? "")-\(workspace?.phase == .connected)") {
            let needsRank = card.rankDisplay.isEmpty
            let needsScore = card.scoreDisplay.isEmpty
            let needsChamp = (card.championUsername ?? "").isEmpty
            guard needsRank || needsScore || needsChamp,
                  let workspace, workspace.phase == .connected else { return }
            let ownAccount = store.snapshot.account
            guard !ownAccount.isEmpty else { return }

            if let rid = card.rankId?.trimmingCharacters(in: .whitespacesAndNewlines), !rid.isEmpty {
                let exact = await WeRunLegacyCardBackfillCache.shared.fetch(
                    workspace: workspace,
                    ownAccount: ownAccount,
                    rankId: rid
                )
                if !exact.ranks.isEmpty {
                    let own = exact.ranks.first(where: { $0.username == ownAccount })
                    if needsRank, let rank = own?.rank, rank > 0 {
                        backfilledRank = "\(rank)"
                    }
                    if needsScore, let steps = own?.steps {
                        backfilledScore = "\(steps)"
                    }
                    if needsChamp, let champ = exact.ranks.first(where: { $0.rank == 1 }) ?? exact.ranks.first {
                        backfilledChampionUsername = champ.username
                        if !champ.nickname.isEmpty {
                            backfilledChampionNickname = champ.nickname
                        }
                    }
                    return
                }
            }

            let result = await WeRunLegacyCardBackfillCache.shared.fetch(
                workspace: workspace,
                ownAccount: ownAccount,
                rankId: nil
            )
            let cardDate = Date(timeIntervalSince1970: messageTimestamp)
            let ownLatest = result.ranks.first(where: { $0.username == ownAccount })
            if Calendar.current.isDateInToday(cardDate) {
                if needsRank {
                    if let rank = ownLatest?.rank, rank > 0 {
                        backfilledRank = "\(rank)"
                    } else if let pr = result.profile?.rank, pr > 0 {
                        backfilledRank = "\(pr)"
                    }
                }
                if needsScore {
                    if let steps = ownLatest?.steps {
                        backfilledScore = "\(steps)"
                    } else if let todaySteps = result.profile?.todaySteps {
                        backfilledScore = "\(todaySteps)"
                    }
                }
                if needsChamp, let champ = result.ranks.first(where: { $0.rank == 1 }) ?? result.ranks.first {
                    backfilledChampionUsername = champ.username
                    if !champ.nickname.isEmpty {
                        backfilledChampionNickname = champ.nickname
                    }
                }
            } else {
                let matchedHistory = result.history.first(where: {
                    Calendar.current.isDate(
                        Date(timeIntervalSince1970: TimeInterval($0.timestamp)),
                        inSameDayAs: cardDate
                    )
                })
                let matchedDay = result.profile?.recentSteps.first(where: {
                    Calendar.current.isDate(
                        Date(timeIntervalSince1970: TimeInterval($0.timestamp)),
                        inSameDayAs: cardDate
                    )
                })
                if needsScore {
                    if let histSteps = matchedHistory?.steps, histSteps > 0 {
                        backfilledScore = "\(histSteps)"
                    } else if let matchedDay {
                        backfilledScore = "\(matchedDay.steps)"
                    }
                }
                if needsRank, let desc = matchedHistory?.rankDesc,
                   let parsedRank = extractWeRunRankNumber(from: desc) {
                    backfilledRank = parsedRank
                    if parsedRank == "1" && needsChamp {
                        backfilledChampionUsername = ownAccount
                    }
                }
                let cardStepInt = UInt32(effectiveScoreDisplay.trimmingCharacters(in: .whitespacesAndNewlines))
                    ?? matchedHistory?.steps
                    ?? matchedDay?.steps
                if let latestSteps = ownLatest?.steps, latestSteps > 0,
                   cardStepInt == nil || latestSteps == cardStepInt {
                    if needsRank, (backfilledRank ?? "").isEmpty, let rank = ownLatest?.rank, rank > 0 {
                        backfilledRank = "\(rank)"
                    }
                    if needsChamp, let champ = result.ranks.first(where: { $0.rank == 1 }) ?? result.ranks.first {
                        backfilledChampionUsername = champ.username
                        if !champ.nickname.isEmpty {
                            backfilledChampionNickname = champ.nickname
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var championAvatar: some View {
        if let champUser = effectiveChampionUsername, !champUser.isEmpty {
            let proxy = store.chatSummary(for: champUser)
                ?? Chat(id: champUser, title: resolvedChampionDisplayName ?? champUser, symbol: "person.fill", tint: 0, group: false)
            Avatar(chat: proxy, size: 24, store: store, workspace: workspace)
                .clipShape(Circle())
        } else if let thumb = card.thumbUrl, let url = URL(string: thumb) {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill()
                } else {
                    fallbackBadge
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(Circle())
        } else {
            fallbackBadge
        }
    }

    private var fallbackBadge: some View {
        Image(systemName: "figure.walk")
            .font(.caption2.bold())
            .foregroundStyle(weRunGreen)
            .frame(width: 24, height: 24)
            .background(weRunGreen.opacity(0.14), in: Circle())
    }
}

private struct CallHistoryBubbleView: View {
    let record: CallHistorySummary
    let outgoing: Bool
    let chat: Chat
    let store: DemoStore
    let native: NativeWorkspace?

    @State private var redialSelection: VoiceDialSelection?

    private var iconName: String {
        if record.video == true {
            return (record.isMissedOrFailed && !outgoing) ? "video.slash.fill" : "video.fill"
        }
        if record.isMissedOrFailed && !outgoing {
            return "phone.down.fill"
        }
        return outgoing ? "phone.arrow.up.right.fill" : "phone.fill"
    }

    private var iconColor: Color {
        if record.missed == true && !outgoing {
            return .red
        }
        if record.isMissedOrFailed {
            return .orange
        }
        return .primary
    }

    private var statusText: String {
        record.localizedStatus(outgoing: outgoing)
    }

    private var localizedLabel: String {
        record.video.map {
            $0 ? AppLanguage.text("视频通话") : AppLanguage.text("语音通话")
        } ?? AppLanguage.text("语音/视频通话")
    }

    private var pillContent: some View {
        HStack(spacing: 8) {
            if !outgoing {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
            }
            Text(verbatim: statusText)
                .font(.subheadline)
                .foregroundStyle((record.missed == true && !outgoing) ? Color.red : .primary)
            if !outgoing && record.missed == true {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
            if outgoing {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(localizedLabel)，\(statusText)")
    }

    var body: some View {
        if !chat.group, let native {
            Button {
                if let selection = native.voiceDialSelection(for: chat, in: store) {
                    redialSelection = selection
                }
            } label: {
                pillContent
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .confirmationDialog(
                AppLanguage.text("发起通话？"),
                isPresented: Binding(
                    get: { redialSelection != nil },
                    set: { if !$0 { redialSelection = nil } }
                ),
                titleVisibility: .visible,
                presenting: redialSelection
            ) { selection in
                Button(AppLanguage.text("语音通话")) {
                    native.dialVoice(selection, for: chat, in: store)
                    redialSelection = nil
                }
                Button(AppLanguage.text("视频通话")) {
                    native.dialVoice(selection, for: chat, in: store, video: true)
                    redialSelection = nil
                }
                Button(AppLanguage.text("取消"), role: .cancel) {
                    redialSelection = nil
                }
            }
        } else {
            pillContent
        }
    }
}
