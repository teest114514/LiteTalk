import CryptoKit
import Foundation

struct LocalSyncEvent: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case messageCommitted, messageUpdated, messageRecalled, contactUpdated, contactRemoved, groupUpdated

        var title: String {
            switch self {
            case .messageCommitted: String(localized: "消息已同步")
            case .messageUpdated: String(localized: "消息信息已更新")
            case .messageRecalled: String(localized: "消息已撤回")
            case .contactUpdated: String(localized: "联系人信息已更新")
            case .contactRemoved: String(localized: "联系人已移除")
            case .groupUpdated: String(localized: "群聊信息已更新")
            }
        }

        var symbol: String {
            switch self {
            case .messageCommitted: "bubble.left"
            case .messageUpdated: "bubble.left.and.exclamationmark.bubble.right"
            case .messageRecalled: "arrow.uturn.backward"
            case .contactUpdated: "person.crop.circle"
            case .contactRemoved: "person.crop.circle.badge.minus"
            case .groupUpdated: "person.2"
            }
        }
    }

    let id: UInt64
    let timestamp: Date
    let kind: Kind
    // The inbox owns all content. The journal stores only optional exact
    // navigation keys and never copies titles, payloads, or media.
    let message: MessageKey?
    // Recall and group changes are scoped to a conversation but don't
    // navigate to a particular message. Older journals omit this field.
    var thread: String? = nil

    struct Change {
        let kind: Kind
        var message: MessageKey? = nil
        var thread: String? = nil

        var navigationKey: MessageKey? {
            guard kind == .messageCommitted || kind == .messageUpdated,
                  let message, (1...512).contains(message.threadID.utf8.count),
                  (1...128).contains(message.serverOrLocalID.utf8.count),
                  !message.serverOrLocalID.hasPrefix("local-") else { return nil }
            return message
        }

        var scopedThread: String? {
            guard let thread, (1...512).contains(thread.utf8.count), !thread.utf8.contains(0) else { return nil }
            switch kind {
            case .messageRecalled: return thread
            case .groupUpdated: return GroupCreationDraft.validRoom(thread) ? thread : nil
            default: return nil
            }
        }
    }

    var isValid: Bool {
        id > 0 && timestamp.timeIntervalSinceReferenceDate.isFinite &&
            (message == nil || Change(kind: kind, message: message).navigationKey == message) &&
            (thread == nil || Change(kind: kind, thread: thread).scopedThread == thread)
    }
}

/// Persisted with the exact account's inbox, in the same atomic commit as
/// synchronized records. Sequence values order observations across restarts.
struct LocalSyncJournal: Codable, Equatable {
    static let capacity = 1_024
    static let pageSize = 24

    struct Cursor: Equatable {
        let journal: UUID
        let after: UInt64
        let first: UInt64?
    }

    struct Replay {
        let from: Cursor
        let events: [LocalSyncEvent]
        let discarded: UInt64
    }

    let epoch: UUID
    private(set) var events: [LocalSyncEvent] = []
    private(set) var bookmark: UInt64 = 0

    init() { epoch = UUID() }

    var isValid: Bool {
        guard events.count <= Self.capacity, events.allSatisfy(\.isValid),
              let first = events.first?.id, let last = events.last?.id,
              last < UInt64.max, first <= last, bookmark <= last else { return false }
        return (events.count == Self.capacity || first == 1) &&
            events.enumerated().allSatisfy { index, event in
                event.id >= first && event.id - first == UInt64(index)
            }
    }

    mutating func append(_ changes: [LocalSyncEvent.Change], at time: Date = .now) {
        guard !changes.isEmpty else { return }
        let previous = events.last?.id ?? 0
        guard UInt64(changes.count) < UInt64.max - previous else { return }
        let dropped = max(0, changes.count - Self.capacity)
        events += changes.suffix(Self.capacity).enumerated().map { index, change in
            .init(id: previous + UInt64(dropped + index + 1), timestamp: time, kind: change.kind,
                  message: change.navigationKey, thread: change.scopedThread)
        }
        if events.count > Self.capacity { events.removeFirst(events.count - Self.capacity) }
    }

    func replay() -> Replay {
        let earliest = events.first?.id ?? 1
        let floor = earliest - 1
        let rows = events.lazy.filter { $0.id > bookmark }.prefix(Self.pageSize)
        return .init(from: .init(journal: epoch, after: bookmark, first: rows.first?.id), events: Array(rows),
                     discarded: bookmark < floor ? floor - bookmark : 0)
    }

    mutating func acknowledge(from cursor: Cursor, through id: UInt64) -> Bool {
        guard cursor.journal == epoch, cursor.after == bookmark,
              let firstPending = events.first(where: { $0.id > bookmark })?.id, cursor.first == firstPending,
              id >= firstPending, id - firstPending < UInt64(Self.pageSize),
              id <= (events.last?.id ?? 0) else { return false }
        bookmark = id
        return true
    }
}

/// A read-only device-specific checkpoint. Parse and authenticate it only
/// after the foreground UI has regranted access to the same exact scope.
/// Seal the sequence so unrelated activity cannot be inferred from gaps.
struct LocalSyncReplayCursor {
    static let length = 48
    private let key: SymmetricKey
    private let scope: Data

    init(journal: LocalSyncJournal, account: String, threads: Set<String>) throws {
        let epoch = journal.epoch.uuid
        let secret = withUnsafeBytes(of: epoch) { Data($0) }
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: .init(data: secret),
            info: Data("xiaomei.sync-replay.cursor.v1".utf8), outputByteCount: 32)
        scope = try JSONEncoder().encode([account] + threads.sorted())
    }

    func encode(_ after: UInt64) throws -> String {
        let bytes = withUnsafeBytes(of: after.bigEndian) { Data($0) }
        let box = try AES.GCM.seal(bytes, using: key, authenticating: scope)
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        return combined.base64EncodedString()
    }

    func decode(_ cursor: String) -> UInt64? {
        guard cursor.utf8.count == Self.length, let data = Data(base64Encoded: cursor),
              let box = try? AES.GCM.SealedBox(combined: data),
              let bytes = try? AES.GCM.open(box, using: key, authenticating: scope),
              bytes.count == 8 else { return nil }
        return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

/// Deliberate, display-only sidecar. Never retains a message row, transfer
/// packet, URL field, embedded quote, or an identifier for content retrieval.
struct LocalRecallSnapshot: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case text, quote, photo, file, video, voice, sticker, link, forwarded, contact, location

        var title: String {
            switch self {
            case .text: String(localized: "文字")
            case .quote: String(localized: "引用回复")
            case .photo: String(localized: "图片")
            case .file: String(localized: "文件")
            case .video: String(localized: "视频")
            case .voice: String(localized: "语音")
            case .sticker: String(localized: "表情")
            case .link: String(localized: "链接或分享")
            case .forwarded: String(localized: "合并转发")
            case .contact: String(localized: "联系人名片")
            case .location: String(localized: "位置")
            }
        }

        var symbol: String {
            switch self {
            case .text, .quote: "text.bubble"
            case .photo: "photo"
            case .file: "doc"
            case .video: "film"
            case .voice: "waveform"
            case .sticker: "face.smiling"
            case .link: "link"
            case .forwarded: "rectangle.on.rectangle"
            case .contact: "person.crop.rectangle"
            case .location: "mappin"
            }
        }
    }

    let id: MessageKey
    let timestamp: TimeInterval
    let observedAt: Date
    let outgoing: Bool
    let sender: String?
    let kind: Kind
    let text: String?
    let detail: String?
    let shortened: Bool

    var messageDate: Date { Date(timeIntervalSince1970: timestamp) }

    init?(_ row: ChatMessage, at now: Date) {
        guard !row.isSystemNotice, row.callHistory == nil, row.body != "消息已撤回",
              TextDelivery.validServerID(row.serviceKey.serverOrLocalID),
              !row.isLocal || row.delivery?.phase == .accepted else { return nil }
        id = row.serviceKey
        timestamp = row.timestamp
        observedAt = now
        outgoing = row.outgoing
        sender = row.groupSenderID.flatMap { MentionScope.validID($0) ? $0 : nil }
        let main: String?
        let secondary: String?
        if row.localPicture == true || row.attachedImage != nil {
            kind = .photo; main = nil; secondary = nil
        } else if let file = row.attachedFile {
            kind = .file; main = file.name; secondary = file.sizeLabel
        } else if let video = row.attachedVideo {
            kind = .video; main = nil; secondary = video.durationLabel
        } else if let voice = row.attachedVoice {
            kind = .voice; main = nil
            secondary = voice.durationMS.map { Duration.milliseconds($0).formatted(.time(pattern: .minuteSecond)) }
        } else if row.attachedSticker != nil {
            kind = .sticker; main = nil; secondary = nil
        } else if let link = row.attachedLink {
            kind = .link; main = link.title; secondary = link.summary
        } else if let forwarded = row.attachedForward {
            kind = .forwarded; main = forwarded.title; secondary = forwarded.summary
        } else if let contact = row.attachedContact {
            kind = .contact; main = contact.nickname; secondary = nil
        } else if let location = row.attachedLocation {
            kind = .location; main = location.name; secondary = nil
        } else {
            kind = row.quoteServerID == nil ? .text : .quote
            main = row.body; secondary = nil
        }
        let excerpt = Self.displayText(main, maxBytes: 4096)
        let subtext = Self.displayText(secondary, maxBytes: 1024)
        text = excerpt.text
        detail = subtext.text
        shortened = excerpt.shortened || subtext.shortened
        guard isValid else { return nil }
    }

    private static func displayText(_ input: String?, maxBytes: Int) -> (text: String?, shortened: Bool) {
        guard let input else { return (nil, false) }
        var result = String.UnicodeScalarView()
        var remaining = maxBytes
        var shortened = false
        for scalar in input.unicodeScalars {
            guard usable(scalar) else { shortened = true; continue }
            let bytes = scalar.utf8.count
            guard bytes <= remaining else { shortened = true; break }
            result.append(scalar)
            remaining -= bytes
        }
        let safe = String(result).trimmingCharacters(in: .whitespacesAndNewlines)
        return (safe.isEmpty ? nil : safe, shortened)
    }

    private static func usable(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (scalar.properties.generalCategory != .control || value == 9 || value == 10 || value == 13) &&
            ![0x061C, 0x200E, 0x200F].contains(value) &&
            !(0x202A...0x202E).contains(value) && !(0x2066...0x2069).contains(value)
    }

    var retainedBytes: Int {
        128 + id.threadID.utf8.count + id.serverOrLocalID.utf8.count + (sender?.utf8.count ?? 0) +
            (text?.utf8.count ?? 0) + (detail?.utf8.count ?? 0)
    }

    var isValid: Bool {
        (1...512).contains(id.threadID.utf8.count) && !id.threadID.utf8.contains(0) &&
            TextDelivery.validServerID(id.serverOrLocalID) && timestamp.isFinite && observedAt.timeIntervalSince1970.isFinite &&
            (sender.map { !outgoing && MentionScope.validID($0) } ?? true) &&
            (text.map { (1...4096).contains($0.utf8.count) && $0.unicodeScalars.allSatisfy(Self.usable) } ?? true) &&
            (detail.map { (1...1024).contains($0.utf8.count) && $0.unicodeScalars.allSatisfy(Self.usable) } ?? true) &&
            ((kind != .text && kind != .quote) || text != nil)
    }
}

struct LocalRecallSnapshotLog: Codable, Equatable {
    static let capacity = 256
    private static let byteBudget = 384 * 1024
    private(set) var entries: [LocalRecallSnapshot] = []

    func validates(recalled: Set<MessageKey>) -> Bool {
        entries.count <= Self.capacity &&
            entries.reduce(0, { $0 + $1.retainedBytes }) <= Self.byteBudget &&
            Set(entries.map(\.id)).count == entries.count &&
            entries.allSatisfy { $0.isValid && recalled.contains($0.id) }
    }

    mutating func record(_ rows: [ChatMessage], keys: Set<MessageKey>, at now: Date = .now) {
        guard !keys.isEmpty else { return }
        var seen = Set(entries.map(\.id))
        var bytes = entries.reduce(0) { $0 + $1.retainedBytes }
        // Prefer already-synchronized content over the mutable outbox mirror.
        let matches = rows.filter { keys.contains($0.serviceKey) }
        let canonical = Set(matches.lazy.filter { !$0.isLocal }.map(\.serviceKey))
        for row in matches where !row.isLocal || !canonical.contains(row.serviceKey) {
            guard !seen.contains(row.serviceKey), let copy = LocalRecallSnapshot(row, at: now) else { continue }
            seen.insert(copy.id)
            entries.append(copy)
            bytes += copy.retainedBytes
            while entries.count > Self.capacity || bytes > Self.byteBudget {
                bytes -= entries.removeFirst().retainedBytes
            }
        }
    }
}

/// Transient, account-scoped pacing. No deferred playback: a burst within
/// the quiet interval is dropped instead of scheduled after the app leaves.
struct ForegroundChatSoundPacer {
    private var recent: [MessageKey] = []
    private var last: ContinuousClock.Instant?

    mutating func take(_ key: MessageKey, at now: ContinuousClock.Instant = .now) -> Bool {
        guard !recent.contains(key), last.map({ now >= $0 + .seconds(2) }) ?? true else { return false }
        last = now
        recent.append(key)
        if recent.count > 64 { recent.removeFirst() }
        return true
    }
}

/// Short-lived call-ID claims are independent of message chimes. Suppressed
/// invitations are not placed on a queue, and replay cannot ring again.
struct ForegroundCallSoundPacer {
    private var consumed: [ForegroundCallNotices.Ringtone.Key: ContinuousClock.Instant] = [:]
    private var last: ContinuousClock.Instant?

    mutating func take(_ ringtone: ForegroundCallNotices.Ringtone, at now: ContinuousClock.Instant = .now) -> Bool {
        consumed = consumed.filter { $0.value > now }
        guard consumed[ringtone.key] == nil, consumed.count < 64,
              ringtone.deadline >= now + ForegroundCallRingCadence.soundLength else { return false }
        consumed[ringtone.key] = ringtone.deadline
        guard last.map({ now >= $0 + .seconds(3) }) ?? true else { return false }
        last = now
        return true
    }
}

struct ForegroundCallRingCadence {
    static let soundLength: Duration = .seconds(3)
    static let interval: Duration = .milliseconds(3500)
    private let ringtone: ForegroundCallNotices.Ringtone
    private(set) var nextPulse: ContinuousClock.Instant

    init(_ ringtone: ForegroundCallNotices.Ringtone, at now: ContinuousClock.Instant = .now) {
        self.ringtone = ringtone
        nextPulse = now
    }

    mutating func takePulse(presented: ForegroundCallNotices.Ringtone?, allowed: Bool,
                            at now: ContinuousClock.Instant) -> Bool {
        guard allowed, presented == ringtone, now >= nextPulse,
              ringtone.deadline >= now + Self.soundLength else { return false }
        nextPulse = now + Self.interval
        return true
    }
}

#if os(iOS)
import AudioToolbox
import SwiftUI
import UIKit

/// A short UI sound; never activates or changes the app's AVAudioSession.
@MainActor
final class ForegroundNoticeSound {
    static let message = ForegroundNoticeSound("AgentWechatSoftPair")
    static let incomingCall = ForegroundNoticeSound("AgentWechatSoftRing")
    private let sound: SystemSoundID

    private init?(_ asset: String) {
        guard let file = Bundle.main.url(forResource: asset, withExtension: "wav") else { return nil }
        var id: SystemSoundID = 0
        guard AudioServicesCreateSystemSoundID(file as CFURL, &id) == 0, id != 0 else { return nil }
        sound = id
    }

    deinit { AudioServicesDisposeSystemSoundID(sound) }

    func play() {
        // Keep kAudioServicesPropertyIsUISound at its OS default.
        AudioServicesPlaySystemSound(sound)
    }

    func playRingPulse() {
        // Alert playback requests vibration alongside the sound according to
        // the iPhone's haptic settings. It does not switch AVAudioSession.
        AudioServicesPlayAlertSoundWithCompletion(sound, nil)
    }
}

@MainActor
struct LocalRecallHistoryPanel: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var protected = true
    @State private var query = ""
    @State private var expanded: MessageKey?
    @State private var pending: Change?
    @State private var confirm = false
    @State private var feedback: String?

    private enum Change {
        case enable, disable, clear

        var title: String {
            switch self {
            case .enable: String(localized: "开启撤回快照？")
            case .disable: String(localized: "关闭并清除撤回快照？")
            case .clear: String(localized: "清除所有撤回快照？")
            }
        }

        var action: String {
            switch self {
            case .enable: String(localized: "开启本机留存")
            case .disable: String(localized: "关闭并清除")
            case .clear: String(localized: "清除全部快照")
            }
        }

        var explanation: String {
            switch self {
            case .enable: String(localized: "仅保留开启后撤回、且这台 iPhone 已收到的正文或附件摘要。不补取历史，不恢复原附件，也不更改会话里的撤回状态。")
            case .disable: String(localized: "停止后续留存，并删除当前账号的全部快照。不会删除聊天记录。")
            case .clear: String(localized: "仅清除当前账号的快照，仍会保留之后符合条件的新快照。")
            }
        }
    }

    private var available: Bool {
        scene == .active && protected && UIApplication.shared.isProtectedDataAvailable &&
            workspace.canManageLocalStorage(in: store)
    }

    var body: some View {
        Group {
            if available {
                Form {
                    controls
                    if store.localRecallHistoryEnabled { records }
                    if let feedback { Section { Text(feedback).font(.footnote).foregroundStyle(.secondary) } }
                }
                .searchable(text: $query, prompt: "搜索会话或快照内容")
            } else {
                ContentUnavailableView("撤回快照暂不可用", systemImage: "lock", description: Text("请解锁并连接当前账号。"))
            }
        }
        .navigationTitle("本机撤回快照")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .alert(pending?.title ?? String(localized: "修改本机留存"), isPresented: $confirm,
                            presenting: pending) { change in
            Button(change.action, role: change == .enable ? nil : .destructive) { apply(change) }
            Button("取消", role: .cancel) {}
        } message: { change in
            Text(change.explanation)
        }
        .onChange(of: available) { _, value in if !value { hidePrivateContent() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            protected = false
            hidePrivateContent()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            protected = true
        }
    }

    private var controls: some View {
        Section {
            LabeledContent(String(localized: "留存状态"), value: store.localRecallHistoryEnabled ? String(localized: "已开启") : String(localized: "未开启"))
            if store.localRecallHistoryEnabled {
                LabeledContent(String(localized: "本机快照"), value: String(localized: "history.recall.count", defaultValue: "\(store.localRecallSnapshotCount) 条"))
                if store.localRecallSnapshotCount > 0 {
                    Button("清除已留存快照", role: .destructive) { ask(.clear) }
                }
                Button("关闭本机留存", role: .destructive) { ask(.disable) }
            } else {
                Button { ask(.enable) } label: {
                    Label("开启撤回快照", systemImage: "archivebox").frame(minHeight: 44)
                }
            }
        } footer: {
            Text(String(localized: "history.recall.limit", defaultValue: "最多留存最近 \(LocalRecallSnapshotLog.capacity) 条或达到空间上限。应用不会发送或导出这些快照。"))
        }
    }

    private var records: some View {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = store.localRecallSnapshots().filter { row in
            input.isEmpty || [store.localConversationDisplayName(row.id.threadID), row.id.threadID,
                              row.kind.title, row.text, row.detail]
                .compactMap { $0 }.contains { $0.localizedStandardContains(input) }
        }
        return Section(String(localized: "已留存")) {
            if rows.isEmpty {
                ContentUnavailableView(input.isEmpty ? String(localized: "暂无可查看的快照") : String(localized: "未找到快照"),
                                       systemImage: input.isEmpty ? "archivebox" : "magnifyingglass")
            }
            ForEach(rows) { row in
                DisclosureGroup(isExpanded: Binding(get: { expanded == row.id },
                                                     set: { expanded = $0 ? row.id : nil })) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let text = row.text { Text(verbatim: text).textSelection(.disabled) }
                        if let detail = row.detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary) }
                        if row.text == nil && row.detail == nil {
                            Text("只留存消息类型，原附件不可打开。").foregroundStyle(.secondary)
                        }
                        if row.shortened {
                            Label("有部分内容未留存", systemImage: "ellipsis").font(.footnote).foregroundStyle(.secondary)
                        }
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                            GridRow {
                                Text("原消息").foregroundStyle(.secondary)
                                Text(row.messageDate, format: .dateTime.month().day().hour().minute())
                            }
                            GridRow {
                                Text("留存于").foregroundStyle(.secondary)
                                Text(row.observedAt, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 5)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: store.localConversationDisplayName(row.id.threadID))
                                .font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(row.outgoing ? String(localized: "history.recall.outgoing", defaultValue: "我 · \(row.kind.title)") : row.kind.title)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: row.kind.symbol).foregroundStyle(.teal)
                    }
                    .frame(minHeight: 44)
                }
            }
        }
    }

    private func ask(_ change: Change) {
        guard available else { return }
        pending = change
        confirm = true
    }

    private func apply(_ change: Change) {
        guard available else { return }
        let success: Bool
        switch change {
        case .enable: success = store.setLocalRecallHistory(enabled: true)
        case .disable: success = store.setLocalRecallHistory(enabled: false)
        case .clear: success = store.clearLocalRecallHistory()
        }
        if success { expanded = nil }
        feedback = success ? nil : String(localized: "未能保存本机更改，原设置未变。")
        pending = nil
    }

    private func hidePrivateContent() {
        expanded = nil
        query = ""
        confirm = false
        pending = nil
        feedback = nil
    }
}

@MainActor
struct LocalSyncActivity<Destination: View>: View {
    let store: DemoStore
    let workspace: NativeWorkspace
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination
    @Environment(\.scenePhase) private var scene
    @State private var mode = Mode.latest
    @State private var limit = LocalSyncJournal.pageSize
    @State private var couldNotMark = false
    @State private var repairReview: RepairPrompt?
    @State private var confirmRepair = false
    @State private var repairTask: Task<Void, Never>?
    @State private var repairGeneration = UUID()
    @State private var repairMessage: String?
    private enum Mode: String, CaseIterable { case latest = "最新", replay = "继续回看" }

    private struct RepairPrompt {
        let scope: UUID
        let review: LocalProjectionReview
    }

    private var permitted: Bool {
        scene == .active && workspace.phase == .connected && workspace.inbox === store
    }

    var body: some View {
        Group {
            if permitted {
                List {
                    Section {
                        Picker("同步记录范围", selection: $mode) {
                            ForEach(Mode.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        Text("仅显示此 iPhone 已保存的同步变化，不记录消息正文。查看不会联网、标记消息已读或重放操作。")
                    }
                    if let journal = store.snapshot.syncJournal {
                        if mode == .latest {
                            Section("最近同步") {
                                eventRows(Array(journal.events.reversed().prefix(limit)))
                                if journal.events.count > limit {
                                    Button("更早的事件") { limit += LocalSyncJournal.pageSize }
                                }
                            }
                        } else {
                            let page = journal.replay()
                            Section {
                                if page.discarded > 0 {
                                    Label(String(localized: "history.sync.pruned", defaultValue: "有 \(page.discarded) 条较早的事件已超出本机保留范围。"), systemImage: "clock.badge.exclamationmark")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                if let last = page.events.last {
                                    eventRows(page.events)
                                    Button("标记本页为已回看") {
                                        guard permitted else { return }
                                        couldNotMark = !store.acknowledgeSyncEvents(from: page.from, through: last.id)
                                    }
                                } else {
                                    ContentUnavailableView("没有待回看的事件", systemImage: "checkmark.circle")
                                }
                            } header: { Text("从上次位置继续") } footer: {
                                Text("只有手动标记本页，才会保存回看位置。")
                            }
                        }
                    } else {
                        ContentUnavailableView("暂无同步记录", systemImage: "clock.arrow.circlepath",
                                               description: Text("新的同步变化会从此版本开始记录。"))
                    }
                    repairSection
                }
                .listStyle(.insetGrouped)
            } else {
                ContentUnavailableView("同步记录不可查看", systemImage: "lock",
                                       description: Text("请返回当前账号并重新打开。"))
            }
        }
        .navigationTitle("同步记录")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: mode) { limit = LocalSyncJournal.pageSize }
        .onChange(of: permitted) { _, active in if !active { stopRepair() } }
        .onDisappear(perform: stopRepair)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in stopRepair() }
        .alert("修复本机同步记录？", isPresented: $confirmRepair,
                            presenting: repairReview) { frozen in
            Button("重新解析本机记录") { repair(frozen) }
            Button(String(localized: "取消"), role: .cancel) { repairReview = nil }
        } message: { frozen in
            Text(String(localized: "history.sync.repair.scope", defaultValue: "将用当前版本重新解析 \(frozen.review.count) 条已保存在这台 iPhone 的消息记录。不会联网或推进同步游标。"))
        }
        .alert("未保存回看位置", isPresented: $couldNotMark) {
            Button("好", role: .cancel) {}
        } message: {
            Text("记录可能已更新，或暂时无法写入本地存储。请查看当前页面再试。")
        }
    }

    @ViewBuilder private var repairSection: some View {
        if store.pendingProjectionCount > 0 || repairMessage != nil || repairTask != nil {
            Section {
                NavigationLink {
                    PendingProjectionPreview(store: store, permitted: { permitted && UIApplication.shared.isProtectedDataAvailable })
                } label: {
                    LabeledContent("本机待处理记录", value: String(store.pendingProjectionCount))
                }
                .disabled(store.pendingProjectionCount == 0)
                if repairTask != nil {
                    ProgressView("正在重新解析…")
                } else if let review = store.reviewLocalProjection() {
                    Button {
                        guard permitted, !workspace.syncing, UIApplication.shared.isProtectedDataAvailable,
                              let scope = workspace.shortcutDraftScope(store: store) else { return }
                        repairReview = .init(scope: scope, review: review)
                        confirmRepair = true
                    } label: { Label("修复本机同步记录", systemImage: "arrow.clockwise.doc") }
                    .disabled(workspace.syncing)
                } else if store.pendingProjectionCount > 0 {
                    Text("这些记录暂不支持修复，仍保留在本机。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let repairMessage { Text(repairMessage).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("本机修复") } footer: {
                Text("只处理手机已经保存的记录。不会重新登录、下载附件或发送消息。")
            }
        }
    }

    private func repair(_ prompt: RepairPrompt) {
        guard permitted, repairTask == nil, let current = repairReview,
              current.scope == prompt.scope, current.review == prompt.review else { return }
        repairReview = nil
        let generation = repairGeneration
        let allowed = {
            repairGeneration == generation && permitted && UIApplication.shared.isProtectedDataAvailable &&
                !workspace.syncing && workspace.shortcutDraftScope(store: store) == prompt.scope
        }
        guard allowed() else { return }
        repairMessage = nil
        repairTask = Task {
            let result = await store.repairLocalProjection(prompt.review, permitted: allowed)
            if repairGeneration == generation {
                repairTask = nil
                if permitted, !Task.isCancelled { repairMessage = result.message }
            }
        }
    }

    private func stopRepair() {
        repairGeneration = UUID()
        repairTask?.cancel()
        repairTask = nil
        repairReview = nil
        confirmRepair = false
        repairMessage = nil
    }

    @ViewBuilder private func eventRows(_ events: [LocalSyncEvent]) -> some View {
        let anchors = store.taskDestinations(events.compactMap { event in event.message.map { ($0, nil) } })
        ForEach(events) { event in
            if let key = event.message, let (chat, anchor) = anchors[key] {
                NavigationLink { destination(chat, anchor) } label: {
                    row(event, chat: store.currentTitle(chat))
                }
                .accessibilityHint("定位原消息，不标记已读")
            } else { row(event, chat: nil) }
        }
    }

    private func row(_ event: LocalSyncEvent, chat: String?) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(event.kind.title).font(.subheadline.weight(.semibold))
                if let chat { Text(verbatim: chat).font(.caption).lineLimit(1) }
                Text(event.timestamp, format: .dateTime.month().day().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: event.kind.symbol).foregroundStyle(.tint)
        }
        .padding(.vertical, 3)
    }
}
@MainActor
private struct PendingProjectionPreview: View {
    let store: DemoStore
    let permitted: () -> Bool
    @State private var limit = 40

    var body: some View {
        Group {
            if permitted(), store.hasOpenLiveInbox {
                let regular = store.snapshot.deferred
                let archive = store.snapshot.deferredOverflow ?? []
                let count = regular.count + archive.count
                List {
                    ForEach(0..<min(limit, count), id: \.self) { index in
                        let isArchived = index >= regular.count
                        let cached = isArchived ? archive[index - regular.count] : ArchivedDeferredCommand(regular[index])
                        NavigationLink {
                            PendingRecordDetail(record: cached, store: store, permitted: permitted)
                        } label: {
                            LabeledContent(String(localized: "pending.record.kind", defaultValue: "指令类型 \(cached.kind)"),
                                           value: ByteCountFormatter.string(fromByteCount: Int64(cached.payload.count), countStyle: .file))
                        }
                    }
                    if count > limit { Button("查看更多") { limit += 40 } }
                }
            } else {
                ContentUnavailableView("本机记录不可查看", systemImage: "lock")
            }
        }
        .navigationTitle("本机待处理记录")
    }
}

@MainActor
private struct PendingRecordDetail: View {
    let record: ArchivedDeferredCommand
    let store: DemoStore
    let permitted: () -> Bool
    @State private var message: ChatMessage?

    private var current: Bool {
        permitted() && store.hasOpenLiveInbox && ((store.snapshot.deferredOverflow ?? []).contains(record) ||
            (record.payload.count <= 64 * 1024 && store.snapshot.deferred.contains(record.unpacked)))
    }

    var body: some View {
        Group {
            if current {
                List {
                    LabeledContent("指令类型", value: String(record.kind))
                    LabeledContent("记录大小", value: ByteCountFormatter.string(fromByteCount: Int64(record.payload.count), countStyle: .file))
                    if let message, !store.isRecalled(message.serviceKey) {
                        Section("可识别内容") { Text(verbatim: String(message.body.prefix(1600))) }
                    } else {
                        Text("没有可安全预览的消息正文；原记录仍保留在本机。").foregroundStyle(.secondary)
                    }
                }
            } else {
                ContentUnavailableView("记录已不可查看", systemImage: "lock")
            }
        }
        .navigationTitle("记录预览")
        .task(id: current) {
            message = nil
            guard current, record.kind == 5, record.payload.count <= 64 * 1024 else { return }
            let command = record.unpacked, account = store.snapshot.account
            let item = await Task.detached(priority: .utility) {
                try? RustSync.reproject([command], account: account).messages.first
            }.value
            guard !Task.isCancelled, current, store.snapshot.account == account else { return }
            message = item
        }
    }
}
#endif
