import Foundation

/// Clipboard-safe download diagnostics. All printable fields are fixed
/// categories, bounded HTTP metadata or local build information.
struct DownloadDiagnostic: Equatable {
    enum Kind: String {
        case file, picturePreview, originalPicture, standardVideo, originalVideo, channels, voice, originalVoice
        case sticker, stickerPreview, stickerPack, media

        static func video(_ copy: VideoKind) -> Self { copy == .original ? .originalVideo : .standardVideo }

        init(_ subject: LocalDownloadTask.Subject) {
            switch subject {
            case .channels: self = .channels
            case .encodedVoice: self = .originalVoice
            case .stickerPack: self = .stickerPack
            case .moments: self = .media
            case .media(let slot), .quotedMedia(let slot):
                switch slot.kind {
                case .file: self = .file
                case .original: self = .originalPicture
                case .preview: self = .picturePreview
                case .movie(let copy): self = .video(copy)
                case .voice: self = .voice
                case .sticker: self = .sticker
                case .stickerThumbnail: self = .stickerPreview
                case .moviePoster: self = .picturePreview
                }
            }
        }
    }

    enum Stage: String { case prepare, request, validate, decode, storage, budget }
    enum Code: String {
        case unavailable, noSource, cancelled, busy, timeout, expired, integrity, unsupported, blockedAddress
        case transport, invalidReply, limit, storage, cache, requestRejected

        init(sticker: StickerDownloadIssue) {
            switch sticker {
            case .noSource: self = .noSource
            case .download: self = .transport
            case .integrity: self = .integrity
            case .format: self = .unsupported
            case .cancelled: self = .cancelled
            case .addressNotApproved: self = .blockedAddress
            case .expired: self = .expired
            case .busy: self = .busy
            case .timeout: self = .timeout
            }
        }
    }

    struct Attempt: Equatable {
        enum Source: UInt8 { case plain = 1, encrypted, enterprise, previewHTTP, previewCDN, previewEncrypted, previewEnterprise
            var name: String {
                switch self {
                case .plain: "sticker_http"
                case .encrypted: "sticker_encrypted"
                case .enterprise: "sticker_enterprise"
                case .previewHTTP: "preview_http"
                case .previewCDN: "preview_cdn"
                case .previewEncrypted: "preview_encrypted"
                case .previewEnterprise: "preview_enterprise"
                }
            }
        }
        private static let stages = [
            "request", "route", "dns", "connect_or_tls", "tcp", "tls", "http_headers", "http_body",
            "integrity", "format", "dns_refresh", "http_client"
        ]
        private static let causes = [
            "started", "ok", "https_upgrade", "pinned", "retry", "timeout", "connection_refused",
            "unreachable", "connection_reset", "certificate_rejected", "handshake_failed", "lookup_failed",
            "blocked", "invalid_headers", "body_too_large", "body_read_failed", "integrity_mismatch",
            "unsupported", "expired", "busy", "cancelled", "other", "empty_body", "no_source", "http_fallback",
            "length_mismatch", "digest_mismatch", "wrong_representation", "transfer_budget"
        ]
        static let bufferBytes = 256
        let source: Source
        let stage: String
        let outcome: String
        let request: UInt8
        let http: UInt16?
        let elapsed: UInt16

        private init(source: Source, stage: String, outcome: String, request: UInt8, http: UInt16?, elapsed: UInt16) {
            self.source = source
            self.stage = stage
            self.outcome = outcome
            self.request = request
            self.http = http
            self.elapsed = elapsed
        }

        static func decode(_ buffer: [UInt8]) -> [Self] {
            guard buffer.count <= bufferBytes, buffer.count.isMultiple(of: 8) else { return [] }
            return stride(from: 0, to: buffer.count, by: 8).compactMap { i in
                guard let source = Source(rawValue: buffer[i]),
                      (1...stages.count).contains(Int(buffer[i+1])),
                      (1...causes.count).contains(Int(buffer[i+2])) else { return nil }
                let stage = stages[Int(buffer[i+1])-1]
                let status = UInt16(buffer[i+4]) | UInt16(buffer[i+5]) << 8
                guard status == 0 || (stage == "http_headers" && (100...599).contains(status)) else { return nil }
                let elapsed = UInt16(buffer[i+6]) | UInt16(buffer[i+7]) << 8
                return .init(source: source, stage: stage, outcome: causes[Int(buffer[i+2])-1],
                             request: buffer[i+3], http: status == 0 ? nil : status, elapsed: elapsed)
            }
        }
    }

    struct Failure: Error, Equatable {
        let stage: Stage
        let code: Code

        static func bridge(_ error: String?) -> Self {
            switch error {
            case "busy": .init(stage: .prepare, code: .busy)
            case "cancelled": .init(stage: .request, code: .cancelled)
            case "transport_unavailable": .init(stage: .request, code: .transport)
            case "media_timeout": .init(stage: .request, code: .timeout)
            case "media_expired": .init(stage: .request, code: .expired)
            case "media_no_source": .init(stage: .prepare, code: .noSource)
            case "media_integrity": .init(stage: .validate, code: .integrity)
            case "media_format": .init(stage: .decode, code: .unsupported)
            case "media_limit": .init(stage: .budget, code: .limit)
            case "media_storage": .init(stage: .storage, code: .storage)
            case "invalid_request", "invalid_state", "invalid_page", "rejected": .init(stage: .prepare, code: .requestRejected)
            case "not_approved", "approval_required": .init(stage: .prepare, code: .blockedAddress)
            case "media_unavailable": .init(stage: .request, code: .unavailable)
            default: .init(stage: .validate, code: .invalidReply)
            }
        }
    }

    let kind: Kind
    let failure: Failure
    let attempts: [Attempt]

    init(_ kind: Kind, _ stage: Stage, _ code: Code, attempts: [Attempt] = []) {
        self.kind = kind
        self.failure = .init(stage: stage, code: code)
        self.attempts = Array(attempts.suffix(32))
    }

    init(_ kind: Kind, error: any Error, stage: Stage = .request) {
        if let failure = error as? Failure {
            self.init(kind, failure.stage, failure.code)
        } else if let traced = error as? StickerReadFailure {
            self.init(kind, .request, .init(sticker: traced.issue), attempts: traced.attempts)
        } else if let issue = error as? StickerDownloadIssue {
            self.init(kind, .request, .init(sticker: issue))
        } else {
            let code: Code
            if error is CancellationError { code = .cancelled }
            else if let choice = error as? FileChoiceError, case .tooLarge = choice { code = .limit }
            else if stage == .decode { code = .unsupported }
            else if stage == .storage { code = .storage }
            else { code = .unavailable }
            self.init(kind, stage, code)
        }
    }

    init(task: LocalDownloadTask) {
        let kind = Kind(task.id)
        switch task.phase {
        case .limited: self.init(kind, .budget, .limit)
        case .cancelled: self.init(kind, .request, .cancelled)
        default: self.init(kind, .request, .unavailable)
        }
    }

    var report: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let build = (1...12).contains(version.utf8.count) && version.utf8.allSatisfy { (48...57).contains($0) }
            ? version : "unknown"
        var lines = ["XiaoeMei download diagnostic v2", "build=\(build)", "kind=\(kind.rawValue)",
                     "stage=\(failure.stage.rawValue)", "result=\(failure.code.rawValue)"]
        for (i, event) in attempts.enumerated() {
            var line = "event.\(i+1) source=\(event.source.name) stage=\(event.stage) result=\(event.outcome)"
            if event.request > 0 { line += " request=\(event.request) elapsed_ms=\(event.elapsed)" }
            if let http = event.http { line += " http=\(http)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}


struct LocalSendTask: Identifiable {
    let key: MessageKey
    let title: String
    let kind: String
    var mediaKind: String = "text"
    let phase: DeliveryPhase
    let date: Date
    let syncedKey: MessageKey?
    let recalled: Bool
    var retryRecorded = false
    var id: MessageKey { key }

    var needsAttention: Bool {
        !retryRecorded && [.queued, .needsReview, .rejected, .notSubmitted].contains(phase)
    }

    var awaitsSync: Bool { phase == .accepted && syncedKey == nil && !recalled }

    var statusTitle: String {
        if recalled { return AppLanguage.text("消息已撤回") }
        if retryRecorded { return AppLanguage.text("已另建重试任务") }
        if syncedKey != nil { return AppLanguage.text("已同步到会话") }
        if awaitsSync { return AppLanguage.text("微信已接受 · 待同步") }
        return phase.title
    }

    var statusSymbol: String {
        if recalled { return "arrow.uturn.backward" }
        if retryRecorded { return "arrow.clockwise" }
        if syncedKey != nil { return "checkmark.circle.fill" }
        if awaitsSync { return "clock.arrow.circlepath" }
        return phase.symbol
    }

    static func describe(_ row: ChatMessage) -> String {
        if row.delivery?.mcpApproved == true { return AppLanguage.text("MCP 已核对文字") }
        if row.delivery?.mcpShareFingerprint != nil { return AppLanguage.text("MCP 已核对链接") }
        if row.delivery?.keywordForward != nil { return AppLanguage.text("关键词转发") }
        if row.delivery?.keywordTestRevision != nil { return AppLanguage.text("关键词通道测试") }
        if row.delivery?.scheduledSummary != nil {
            return row.delivery?.manualSummaryBatch == nil ? AppLanguage.text("定时摘要投递") : AppLanguage.text("手动摘要投递")
        }
        if row.localPicture == true { return row.originalPhotoSource == nil ? AppLanguage.text("图片") : AppLanguage.text("原图") }
        if row.attachedVideo != nil { return row.attachedVideo?.originalSource == nil ? AppLanguage.text("视频") : AppLanguage.text("原始视频") }
        if row.attachedFile != nil { return AppLanguage.text("文件") }
        if row.attachedVoice != nil { return AppLanguage.text("语音") }
        if row.attachedSticker != nil { return AppLanguage.text("表情") }
        if row.attachedLink != nil { return AppLanguage.text("链接") }
        return row.quoteServerID == nil ? AppLanguage.text("文字") : AppLanguage.text("引用回复")
    }

    static func classify(_ row: ChatMessage) -> String {
        if row.localPicture == true { return "image" }
        if row.attachedFile != nil { return "file" }
        if row.attachedVideo != nil { return "video" }
        if row.attachedVoice != nil { return "voice" }
        if row.attachedSticker != nil { return "sticker" }
        if row.attachedLink != nil { return "link" }
        return row.quoteServerID == nil ? "text" : "reply"
    }
}

struct LocalSendLookup {
    private let operation: UUID?
    private let text: PeerSearchQuery

    init(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        operation = Self.operationID(value)
        text = PeerSearchQuery(value)
    }

    var isExactOperation: Bool { operation != nil }
    var isEmpty: Bool { text.isEmpty }

    static func operationID(_ raw: String) -> UUID? {
        let value = raw.lowercased()
        let id = value.hasPrefix("local-") ? String(value.dropFirst(6)) : value
        guard id.utf8.count == 36 else { return nil }
        return UUID(uuidString: id)
    }

    func matches(_ task: LocalSendTask) -> Bool {
        if let operation { return Self.operationID(task.key.serverOrLocalID) == operation }
        return text.matches([task.title, task.key.threadID, task.kind, task.statusTitle])
    }
}

struct LocalSendReceipt {
    struct Related {
        let key: MessageKey
        let operation: String
    }
    let task: LocalSendTask
    let operation: String
    let protocolClientID: UInt32
    let serverID: String?
    let original: Related?
    let retry: Related?
}

struct LocalDownloadTask: Identifiable, Equatable {
    enum Subject: Hashable {
        case media(AutomaticMediaItem.Slot)
        case quotedMedia(AutomaticMediaItem.Slot)
        case encodedVoice(MessageKey)
        case channels(MessageKey)
        case stickerPack(String)
        case moments(post: String, index: UInt32, preview: Bool)

        static func attachment(_ key: MessageKey, kind: AutomaticMediaItem.Slot.Kind, quoted: Bool) -> Self {
            quoted ? .quotedMedia(.init(key: key, kind: kind)) : .media(.init(key: key, kind: kind))
        }

        var quoted: Bool {
            if case .quotedMedia = self { return true }
            return false
        }

        var key: MessageKey? {
            switch self {
            case .media(let slot), .quotedMedia(let slot): slot.key
            case .channels(let key), .encodedVoice(let key): key
            case .stickerPack, .moments: nil
            }
        }

        var title: String {
            switch self {
            case .media(let slot), .quotedMedia(let slot):
                let title = if case .preview(let variant) = slot.kind { variant.title } else { slot.kind.title }
                return quoted ? AppLanguage.text("tasks.quote.title", defaultValue: "引用 · \(title)") : title
            case .encodedVoice: return AppLanguage.text("语音原件（SILK）")
            case .channels: return AppLanguage.text("视频号")
            case .stickerPack: return AppLanguage.text("免费表情包")
            case .moments(_, _, let preview): return preview ? "朋友圈预览" : "朋友圈媒体"
            }
        }

        var mcpVariant: LocalMediaStatus.Variant? {
            switch self {
            case .media(let slot), .quotedMedia(let slot): .init(slot.kind)
            case .encodedVoice: .voiceEncoded
            case .channels: .channels
            case .stickerPack, .moments: nil
            }
        }
    }

    enum Phase: Equatable {
        case queued, downloading, receiving(UInt64, UInt64), verifying, verified, cached, unavailable, limited, cancelled

        var title: String {
            switch self {
            case .queued: AppLanguage.text("等待自动下载")
            case .downloading, .receiving: AppLanguage.text("下载中")
            case .verifying: AppLanguage.text("正在校验")
            case .verified: AppLanguage.text("已校验")
            case .cached: AppLanguage.text("本机有已校验副本")
            case .unavailable: AppLanguage.text("未取得已校验副本")
            case .limited: AppLanguage.text("超出自动下载额度")
            case .cancelled: AppLanguage.text("已取消")
            }
        }

        var symbol: String {
            switch self {
            case .queued: "clock"
            case .downloading, .receiving, .verifying: "arrow.down.circle"
            case .verified, .cached: "checkmark.circle"
            case .cancelled: "xmark.circle"
            case .unavailable, .limited: "exclamationmark.circle"
            }
        }

        var isActive: Bool {
            switch self { case .downloading, .receiving, .verifying: true; default: false }
        }

        var retryable: Bool { self == .unavailable || self == .limited || self == .cancelled }

        var mcpStatus: String {
            switch self {
            case .queued: "queued"
            case .downloading, .receiving: "downloading"
            case .verifying: "verifying"
            case .verified: "verified"
            case .cached: "cached"
            case .unavailable: "unavailable"
            case .limited: "limited"
            case .cancelled: "cancelled"
            }
        }

        static func automatic(_ value: AutomaticMediaActivity.Phase) -> Self {
            switch value {
            case .fetching: .downloading
            case .receiving(let bytes, let total): .receiving(bytes, total)
            case .verifying: .verifying
            case .unavailable: .unavailable
            case .connectionLimit: .limited
            }
        }
    }

    let id: Subject
    let phase: Phase
    let date: Date?
    var diagnostic: DownloadDiagnostic? = nil
}

/// An in-memory review of one exact source and representation. Unlike the
/// job list, it can hold decoded metadata, and it never leaves this device.
struct LocalDownloadRetry: Identifiable {
    let id = UUID()
    let subject: LocalDownloadTask.Subject
    let lease: UUID
    let message: ChatMessage?
    let quote: EmbeddedQuoteExcerpt?

    init?(task: LocalDownloadTask, lease: UUID, store: DemoStore, originalOffered: Bool) {
        guard task.phase.retryable || task.phase == .queued, store.hasOpenLiveInbox else { return nil }
        self.subject = task.id
        self.lease = lease
        if case .stickerPack(let pack) = subject {
            guard StickerLibraryEdit.validArchivePack(pack) else { return nil }
            message = nil
            quote = nil
            return
        }
        guard let key = subject.key, let variant = subject.mcpVariant,
              let row = store.localReadMessage(key, thread: key.threadID) else { return nil }
        if subject.quoted {
            guard let excerpt = store.quotedMedia(for: key), excerpt.mediaVariants.contains(variant),
                  variant != .originalImage || originalOffered else { return nil }
            quote = excerpt
        } else {
            let status = LocalMediaStatus.project(row, id: "", observation: .init(originalAvailable: originalOffered))
            guard status.copies.contains(where: { $0.variant == variant }) else { return nil }
            quote = nil
        }
        message = row
    }

    func sourceStillMatches(in store: DemoStore) -> Bool {
        guard store.hasOpenLiveInbox else { return false }
        if case .stickerPack = subject { return true }
        guard let key = subject.key, let message, store.localReadMessage(key, thread: key.threadID) == message else { return false }
        return !subject.quoted || store.quotedMedia(for: key) == quote
    }
}

/// Session-memory only and payload-free. A late completion cannot overwrite
/// a newer attempt at the same attachment or another account's activity.
struct LocalDownloadJournal {
    struct Token: Equatable {
        let id = UUID()
        let subject: LocalDownloadTask.Subject
    }

    private struct Active {
        let token: Token
        let started: Date
        let limit: UInt64?
        let exact: Bool
        var phase: LocalDownloadTask.Phase
        var diagnostic: DownloadDiagnostic? = nil
    }

    private var active: [LocalDownloadTask.Subject: Active] = [:]
    private var recent: [LocalDownloadTask] = []

    var activeRows: [LocalDownloadTask] {
        active.values.sorted { $0.started > $1.started }.map {
            .init(id: $0.token.subject, phase: $0.phase, date: $0.started)
        }
    }

    var recentRows: [LocalDownloadTask] { recent }
    mutating func removeMessages(_ keys: Set<MessageKey>) {
        active = active.filter { $0.key.key.map { !keys.contains($0) } ?? true }
        recent.removeAll { $0.id.key.map(keys.contains) ?? false }
    }

    mutating func clearCompleted() { recent.removeAll() }

    mutating func begin(_ subject: LocalDownloadTask.Subject, size: AttachmentStaging.Boundary?,
                        at now: Date = .now) -> Token? {
        guard active[subject] == nil, active.count < 8 else { return nil }
        recent.removeAll { $0.id == subject }
        let token = Token(subject: subject)
        let total: UInt64?
        if case .exact(let size)? = size { total = size } else { total = nil }
        active[subject] = .init(token: token, started: now, limit: size?.limit, exact: total != nil,
                               phase: total.map { .receiving(0, $0) } ?? .downloading)
        return token
    }

    mutating func progress(_ token: Token, bytes: UInt64) {
        guard var job = active[token.subject], job.token == token, job.exact,
              let limit = job.limit, bytes <= limit,
              case .receiving(let previous, _) = job.phase, bytes > previous else { return }
        job.phase = bytes == limit ? .verifying : .receiving(bytes, limit)
        active[token.subject] = job
    }

    mutating func annotate(_ token: Token, _ diagnostic: DownloadDiagnostic) {
        guard active[token.subject]?.token == token else { return }
        active[token.subject]?.diagnostic = diagnostic
    }

    mutating func finish(_ token: Token, outcome: LocalDownloadTask.Phase, at now: Date = .now) {
        guard let job = active[token.subject], job.token == token,
              outcome == .verified || outcome == .unavailable || outcome == .cancelled else { return }
        active.removeValue(forKey: token.subject)
        recent.insert(.init(id: token.subject, phase: outcome, date: now,
                            diagnostic: outcome == .unavailable ? job.diagnostic : nil), at: 0)
        if recent.count > 32 { recent.removeLast() }
    }
}

#if os(iOS)
import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// An explicit tap writes only the report to the local clipboard.
@MainActor
struct DownloadLogButton: View {
    let diagnostic: DownloadDiagnostic
    @Environment(\.scenePhase) private var scene
    @State private var copied = false

    var body: some View {
        Button {
            guard scene == .active else { return }
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: diagnostic.report]], options: [
                .localOnly: true, .expirationDate: Date().addingTimeInterval(600)
            ])
            copied = true
        } label: {
            Label(copied ? AppLanguage.text("已复制日志") : AppLanguage.text("复制下载日志"),
                  systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.footnote.weight(.medium))
                .frame(minHeight: 30)
        }
        .buttonStyle(.borderless)
        .disabled(scene != .active)
        .onChange(of: diagnostic.report) { copied = false }
    }
}

@MainActor
private struct VoiceRetryDriver: VoiceSubmissionDriver {
    let workspace: NativeWorkspace
    let store: DemoStore
    let lease: UUID
    let permitted: () -> Bool
    var account: String { workspace.account }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        guard permitted(), workspace.foregroundInboxScope(store: store) == lease,
              store.ownsPendingVoice(intent) else { return .notSubmitted }
        return await workspace.submitVoice(intent)
    }
}

@MainActor
private struct LocalVoiceRetryPanel: View {
    struct Route {
        let anchor: MessageKey
        let review: FailedVoiceRetry
        let lease: UUID
    }
    let route: Route
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var player = VoicePlayer()
    @State private var audio: VoiceRetryAudio?
    @State private var picking = false
    @State private var importing: Task<Void, Never>?
    @State private var sending: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var result: VoiceRecordingResult?
    @State private var issue: String?

    private var currentAccount: Bool {
        scene != .background && UIApplication.shared.isProtectedDataAvailable &&
            workspace.connectedInboxLease(store: store) == route.lease
    }
    private var active: Bool { scene == .active && currentAccount }
    private var stillMatches: Bool { store.failedVoiceRetry(route.anchor) == route.review }

    var body: some View {
        NavigationStack {
            Group {
                if currentAccount {
                    Form {
                        Section("续发范围") {
                            Text(verbatim: store.localConversationDisplayName(route.review.recipient)).font(.headline)
                            Text(verbatim: route.review.recipient).font(.caption).foregroundStyle(.secondary)
                            LabeledContent("已确认", value: "\(route.review.confirmed) 段")
                            LabeledContent("此次最多续发", value: "\(route.review.remaining) 段")
                        }
                        controls
                    }
                } else {
                    ContentUnavailableView("语音续发不可用", systemImage: "lock")
                }
            }
            .navigationTitle("续发语音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(result == nil ? "取消" : "完成") { clear(); dismiss() }.disabled(sending != nil)
            } }
        }
        .onAppear { if active, stillMatches { audio = store.voiceAudioForRetry(route.review) } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { choice in
            if case .success(let url) = choice { load(url) }
        }
        .interactiveDismissDisabled(sending != nil)
        .task(id: player.playing) {
            while player.playing && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                if !Task.isCancelled { player.tick() }
            }
        }
        .onChange(of: scene) { _, phase in if phase != .active { player.pause() } }
        .onChange(of: currentAccount) { _, current in if !current { clear() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            store.clearVoiceRetryAudio()
            clear()
        }
        .onDisappear { clear() }
    }

    private var controls: some View {
        Section {
            if let result { Text(resultLabel(result)) }
            else if sending != nil { ProgressView("正在续发剩余语音…") }
            else if importing != nil { ProgressView("正在核验原音频…") }
            else if stillMatches {
                if let audio {
                    Label("与原录音指纹一致", systemImage: "checkmark.circle").foregroundStyle(.teal)
                    Button(player.playing ? "暂停试听" : "试听下一段") { preview(audio) }.disabled(!active)
                    Button("确认续发 \(route.review.remaining) 段语音") { send(audio) }.disabled(!active)
                }
                Button(audio == nil ? "从「文件」选择原音频" : "重新选择原音频") { picking = true }
                    .disabled(!active)
            } else { Text("原任务已变化，请返回任务列表重新核对。") }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("已确认的段不会重发。若任何一段结果不确定，剩余段不会继续提交。")
        }
    }

    private func resultLabel(_ result: VoiceRecordingResult) -> String {
        switch result {
        case .complete(let count): "微信已接受全部 \(count) 段，聊天记录仍需同步。"
        case .stopped(let confirmed, let total, let uncertain):
            uncertain ? "已确认 \(confirmed)/\(total) 段。有一段结果待确认，已停止。" :
                        "已确认 \(confirmed)/\(total) 段。其余未继续提交。"
        case .notStarted: "未提交。请检查连接、任务和本机存储后重试。"
        }
    }

    private func preview(_ audio: VoiceRetryAudio) {
        guard active, stillMatches, let note = audio.notes.dropFirst(route.review.confirmed).first else { return }
        do {
            if player.playing { player.pause() }
            else if player.duration == 0 { try player.start(note.wav) }
            else { try player.resume() }
        } catch { issue = "暂时无法播放试听。"; player.stop() }
    }

    private func load(_ url: URL) {
        guard currentAccount, stillMatches, importing == nil else { return }
        player.stop()
        audio = nil
        issue = nil
        let id = generation
        importing = Task {
            defer { if generation == id { importing = nil } }
            do {
                let value = try await VoiceRetryAudio.read(url)
                guard generation == id, !Task.isCancelled, currentAccount, stillMatches else { return }
                if route.review.matches(value) { audio = value }
                else { issue = "音频内容与原任务不同，不会发送。" }
            } catch {
                if generation == id, !Task.isCancelled, currentAccount { issue = "无法读取原音频。" }
            }
        }
    }

    private func send(_ audio: VoiceRetryAudio) {
        guard active, stillMatches, route.review.matches(audio), importing == nil, sending == nil else { return }
        player.stop()
        issue = nil
        let id = generation
        let allowed = { generation == id && active }
        let driver = VoiceRetryDriver(workspace: workspace, store: store, lease: route.lease, permitted: allowed)
        sending = Task {
            defer { if generation == id { sending = nil } }
            let outcome = await store.resumeVoiceRecording(route.review, audio: audio, confirmedRecipient: route.review.recipient,
                                                           permitted: allowed, using: driver)
            guard generation == id, !Task.isCancelled, currentAccount else { return }
            if case .notStarted = outcome { issue = resultLabel(outcome) }
            else { self.audio = nil; result = outcome }
        }
    }

    private func clear() {
        generation = UUID()
        importing?.cancel()
        sending?.cancel()
        importing = nil
        sending = nil
        player.stop()
        audio = nil
    }
}

@MainActor
private struct ReviewedFileRetryDriver: FileSubmissionDriver, DiskFileSubmissionDriver {
    let workspace: NativeWorkspace
    let store: DemoStore
    let review: FailedFileRetry
    let scope: UUID
    let permitted: () -> Bool
    var account: String { workspace.account }

    private func admitted(_ delivery: TextDelivery, file: PickedOutgoingFile, recipient: String) -> Bool {
        permitted() && workspace.foregroundInboxScope(store: store) == scope && recipient == review.key.threadID &&
            store.ownsFileRetry(delivery, file: file, reviewed: review)
    }

    func submitFile(_ input: FileSubmission) async -> TextSubmissionOutcome {
        guard admitted(input.delivery, file: .ordinary(input.file), recipient: input.confirmedRecipient) else { return .notSubmitted }
        return await workspace.submitFile(input)
    }

    func submitDiskFile(_ input: DiskFileSubmission) async -> TextSubmissionOutcome {
        guard admitted(input.delivery, file: .disk(input.file), recipient: input.confirmedRecipient) else { return .notSubmitted }
        return await workspace.submitDiskFile(input)
    }
}

private enum VisualSendRetry {
    case picture(FailedPictureRetry)
    case video(FailedVideoRetry)

    enum Selection {
        case picture(OutgoingPicture)
        case video(OutgoingVideo)

        var thumbnail: CGImage? {
            switch self {
            case .picture(let selected): PickedPhoto.reviewThumbnail(selected.jpeg)
            case .video(let selected): PickedPhoto.reviewThumbnail(selected.poster)
            }
        }
    }

    var key: MessageKey {
        switch self {
        case .picture(let review): review.key
        case .video(let review): review.key
        }
    }

    var isVideo: Bool {
        if case .video = self { return true }
        return false
    }

    var original: Bool {
        switch self {
        case .picture(let review): review.originalSource != nil
        case .video(let review): review.video.originalSource != nil
        }
    }

    var subject: String { isVideo ? "视频" : "图片" }
    var quality: String {
        isVideo ? (original ? "原始视频" : "标准视频") : (original ? "原图" : "压缩图片")
    }

    func retained(in store: DemoStore) -> Bool {
        switch self {
        case .picture(let review): store.failedPictureRetry(key) == review
        case .video(let review): store.failedVideoRetry(key) == review
        }
    }

    func matches(_ selection: Selection) -> Bool {
        switch (self, selection) {
        case (.picture(let review), .picture(let selected)): review.matches(selected)
        case (.video(let review), .video(let selected)): review.matches(selected)
        default: false
        }
    }

    func loadPhotoLibrary(_ item: PhotosPickerItem) async throws -> Selection? {
        if isVideo {
            if original {
                return try await item.loadTransferable(type: PickedOriginalVideo.self).map { .video($0.selection.payload) }
            }
            return try await item.loadTransferable(type: PickedVideo.self).map { .video($0.payload) }
        }
        if original {
            return try await item.loadTransferable(type: PickedOriginalPhoto.self).map { .picture($0.photo.picture) }
        }
        return try await item.loadTransferable(type: PickedPhoto.self).map { .picture($0.picture) }
    }

    func loadFile(_ url: URL) async throws -> Selection {
        let original = original
        if isVideo { return .video(try await PickedVideo.importMovie(url, original: original).payload) }
        let load = Task.detached(priority: .userInitiated) {
            if original { return try PickedOriginalPhoto.importImage(url).picture }
            let input = try DiskOutgoingFile.stage(url, name: "source.image", minimum: 1, maximum: 50 * 1024 * 1024)
            defer { withExtendedLifetime(input) {} }
            return try PickedPhoto.importImage(input.staging.url).picture
        }
        return try await withTaskCancellationHandler { .picture(try await load.value) } onCancel: { load.cancel() }
    }
}

@MainActor
private struct ReviewedVisualRetryDriver: PictureSubmissionDriver, VideoSubmissionDriver {
    let workspace: NativeWorkspace
    let store: DemoStore
    let target: VisualSendRetry
    let lease: UUID
    let permitted: () -> Bool
    var account: String { workspace.account }

    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome {
        guard case .picture(let review) = target, permitted(),
              workspace.foregroundInboxScope(store: store) == lease,
              store.ownsPictureRetry(intent, reviewed: review) else { return .notSubmitted }
        return await workspace.submitPicture(intent)
    }

    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome {
        guard case .video(let review) = target, permitted(),
              workspace.foregroundInboxScope(store: store) == lease,
              store.ownsVideoRetry(intent, reviewed: review) else { return .notSubmitted }
        return await workspace.submitVideo(intent)
    }
}

@MainActor
private struct LocalVisualRetryPanel: View {
    struct Review {
        let target: VisualSendRetry
        let lease: UUID
        let recipientTitle: String
    }

    let review: Review
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var photoItem: PhotosPickerItem?
    @State private var working: Task<Void, Never>?
    @State private var sending: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var selected: VisualSendRetry.Selection?
    @State private var thumbnail: CGImage?
    @State private var result: FailedSendRetryResult?
    @State private var note: String?

    private var target: VisualSendRetry { review.target }
    private var currentAccount: Bool {
        scene != .background && UIApplication.shared.isProtectedDataAvailable &&
            workspace.connectedInboxLease(store: store) == review.lease
    }
    private var canAct: Bool { scene == .active && currentAccount && workspace.foregroundInboxScope(store: store) == review.lease }
    private var eligible: Bool { target.retained(in: store) }

    var body: some View {
        NavigationStack {
            Group {
                if currentAccount {
                    Form {
                        Section("原发送任务") {
                            Text(verbatim: review.recipientTitle).font(.headline)
                            Text(verbatim: target.key.threadID).font(.caption).foregroundStyle(.secondary)
                            LabeledContent("画质", value: target.quality)
                        }
                        controls
                    }
                } else {
                    ContentUnavailableView("重试不可用", systemImage: "lock", description: Text("账号连接已变化。"))
                }
            }
            .navigationTitle("重试发送" + target.subject)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { clear(); dismiss() }.disabled(sending != nil)
                }
            }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photoItem,
                      matching: target.isVideo ? .videos : .images, preferredItemEncoding: .current)
        .onChange(of: photoItem) { _, item in
            if let item { prepare { try await target.loadPhotoLibrary(item) } }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [target.isVideo ? .movie : .image]) { outcome in
            guard currentAccount, eligible else { return }
            if case .success(let url) = outcome { prepare { try await target.loadFile(url) } }
            else { note = "无法读取文件，请重新选择原素材。" }
        }
        .interactiveDismissDisabled(sending != nil)
        .onChange(of: currentAccount) { _, current in if !current { clear() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in clear() }
        .onDisappear { clear() }
    }

    private var controls: some View {
        Section {
            if let result, case .attempt(_, let phase) = result {
                Label(phase == .accepted ? "微信已接受 · 待同步" : phase.title, systemImage: phase.symbol)
            } else if sending != nil {
                ProgressView("正在重新发送" + target.subject + "…")
            } else if working != nil {
                ProgressView("正在核对原素材…")
            } else if let selected, eligible {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 170)
                        .clipShape(.rect(cornerRadius: 12))
                }
                if case .video(let video) = selected, let duration = video.summary.durationLabel {
                    LabeledContent("视频时长", value: duration)
                }
                Label("内容与画质一致", systemImage: "checkmark.circle").foregroundStyle(.teal)
                Button { send() } label: {
                    Label("确认重试发送", systemImage: "paperplane").frame(minHeight: 44)
                }
                .disabled(!canAct)
                picker
            } else if eligible {
                picker
            } else {
                Text("原任务已不能重试。请返回任务列表核对。")
            }
            if let message = note ?? result?.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            if target.isVideo {
                Text("核对原视频后按原画质重新准备。确认后只向同一收件人新建一次发送，不保存视频副本。")
            } else {
                Text("只有本机核验通过并经你确认，才会向同一收件人新建一次发送。原任务保留，图片内容不随任务保存。")
            }
        }
    }

    private var picker: some View {
        Menu {
            Button("从照片选择", systemImage: "photo") { resetSelection(); choosingPhoto = true }
            Button("从文件选择", systemImage: "folder") { resetSelection(); choosingFile = true }
        } label: {
            Label((selected == nil ? "选择原" : "重新选择") + target.subject,
                  systemImage: target.isVideo ? "film" : "photo.badge.plus").frame(minHeight: 44)
        }
        .disabled(!canAct)
    }

    private func prepare(_ load: @escaping () async throws -> VisualSendRetry.Selection?) {
        guard currentAccount, eligible, working == nil, sending == nil else { return }
        let id = generation
        working = Task {
            defer { if generation == id { working = nil } }
            let content = try? await load()
            guard generation == id, !Task.isCancelled, currentAccount, eligible else { return }
            guard let content, target.matches(content) else {
                note = "无法核验。请从最初来源重新选择同一素材，未发送。"
                return
            }
            selected = content
            thumbnail = content.thumbnail
        }
    }

    private func send() {
        guard canAct, eligible, let selected, working == nil, sending == nil else { return }
        let id = generation
        let permitted = { generation == id && canAct }
        let driver = ReviewedVisualRetryDriver(workspace: workspace, store: store, target: target,
                                              lease: review.lease, permitted: permitted)
        note = nil
        result = nil
        sending = Task {
            defer { if generation == id { sending = nil } }
            let outcome: FailedSendRetryResult
            switch (target, selected) {
            case (.picture(let review), .picture(let picture)):
                outcome = await store.submitReviewedPictureRetry(review, selected: picture,
                    confirmedRecipient: review.key.threadID, permitted: permitted, using: driver)
            case (.video(let review), .video(let video)):
                outcome = await store.submitReviewedVideoRetry(review, selected: video,
                    confirmedRecipient: review.key.threadID, permitted: permitted, using: driver)
            default: return
            }
            if generation == id, currentAccount, !Task.isCancelled {
                if case .attempt = outcome { resetSelection() }
                result = outcome
            }
        }
    }

    private func resetSelection() {
        selected = nil
        thumbnail = nil
        photoItem = nil
        note = nil
        result = nil
    }

    private func clear() {
        generation = UUID()
        working?.cancel(); working = nil
        sending?.cancel(); sending = nil
        choosingPhoto = false; choosingFile = false
        resetSelection()
    }
}

@MainActor
private struct LocalFileRetryPanel: View {
    struct Review {
        let target: FailedFileRetry
        let lease: UUID
        let recipientTitle: String
    }
    let review: Review
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var checking: Task<Void, Never>?
    @State private var sending: Task<Void, Never>?
    @State private var reusingUpload = false
    @State private var generation = UUID()
    @State private var selected: PickedOutgoingFile?
    @State private var result: FailedSendRetryResult?
    @State private var note: String?

    private var currentAccount: Bool {
        scene != .background && UIApplication.shared.isProtectedDataAvailable &&
            workspace.connectedInboxLease(store: store) == review.lease
    }
    private var canAct: Bool { scene == .active && currentAccount && workspace.foregroundInboxScope(store: store) == review.lease }
    private var stillEligible: Bool { store.failedFileRetry(review.target.key) == review.target }

    var body: some View {
        NavigationStack {
            Group {
                if currentAccount {
                    Form {
                        Section("原发送任务") {
                            Text(verbatim: review.recipientTitle).font(.headline)
                            Text(verbatim: review.target.key.threadID).font(.caption).foregroundStyle(.secondary)
                            LabeledContent("文件", value: review.target.file.name)
                            if let size = review.target.file.sizeLabel { LabeledContent("大小", value: size) }
                        }
                        controls
                    }
                } else {
                    ContentUnavailableView("文件重试不可用", systemImage: "lock", description: Text("账号连接已变化。"))
                }
            }
            .navigationTitle("重试发送文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { clear(); dismiss() }.disabled(sending != nil)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { outcome in
            guard currentAccount, stillEligible else { return }
            if case .success(let url) = outcome { prepare(url) }
            else { note = "无法读取选择的文件。请从「文件」重新选择。" }
        }
        .interactiveDismissDisabled(sending != nil)
        .onChange(of: currentAccount) { _, current in if !current { clear() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in clear() }
        .onDisappear { clear() }
    }

    private var controls: some View {
        Section {
            if let result, case .attempt(_, let phase) = result {
                Label(phase == .accepted ? "微信已接受 · 待同步" : phase.title, systemImage: phase.symbol)
            } else if sending != nil {
                ProgressView(reusingUpload ? "正在校验旧上传并发送…" : "正在重新上传并发送…")
            } else if checking != nil {
                ProgressView("正在比对原文件…")
            } else if stillEligible {
                if workspace.hasCompletedUpload(review.target, in: store) {
                    Label("大文件已上传，消息尚未提交", systemImage: "checkmark.icloud")
                        .foregroundStyle(.teal)
                    Button {
                        reuseUpload()
                    } label: {
                        Label("校验旧上传并发送", systemImage: "paperplane").frame(minHeight: 44)
                    }
                    .disabled(!canAct)
                }
                if let selected {
                    Label("名称、大小和 SHA-256 一致", systemImage: "checkmark.circle").foregroundStyle(.teal)
                    Button { send(selected) } label: {
                        Label("确认重新上传并发送", systemImage: "paperplane").frame(minHeight: 44)
                    }
                    .disabled(!canAct)
                }
                Button(selected == nil ? "从「文件」选择原文件" : "重新选择文件") {
                    note = nil
                    importing = true
                }
                .disabled(!canAct)
            } else {
                Text("原任务已不能重试。请返回任务列表核对。")
            }
            if let message = note ?? result?.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("复用上传时先回读校验，再用原发送 ID 提交。另选原文件则会新建任务并重新上传。")
        }
    }

    private func prepare(_ url: URL) {
        guard currentAccount, checking == nil, sending == nil, stillEligible else { return }
        selected = nil
        note = nil
        result = nil
        let id = generation
        checking = Task {
            defer { if generation == id { checking = nil } }
            do {
                let value = try await review.target.prepare(url)
                if generation == id, !Task.isCancelled, currentAccount, stillEligible { selected = value }
            } catch {
                if generation == id, !Task.isCancelled, currentAccount {
                    note = "未选中可读取的原始文件。名称、大小和内容必须完全一致。"
                }
            }
        }
    }

    private func send(_ file: PickedOutgoingFile) {
        guard canAct, stillEligible, selected?.id == file.id, sending == nil else { return }
        let id = generation
        let driver = ReviewedFileRetryDriver(workspace: workspace, store: store, review: review.target,
                                            scope: review.lease, permitted: { generation == id && canAct })
        note = nil
        result = nil
        reusingUpload = false
        sending = Task {
            defer { if generation == id { sending = nil } }
            let outcome = await store.submitReviewedFileRetry(review.target, selected: file,
                confirmedRecipient: review.target.key.threadID, permitted: { generation == id && canAct }, using: driver)
            if generation == id, currentAccount, !Task.isCancelled {
                result = outcome
                if case .attempt = outcome { selected = nil }
            }
        }
    }

    private func reuseUpload() {
        guard canAct, stillEligible, sending == nil, checking == nil,
              workspace.hasCompletedUpload(review.target, in: store) else { return }
        let id = generation
        note = nil
        result = nil
        selected = nil
        reusingUpload = true
        let permitted = { generation == id && canAct }
        sending = Task {
            defer { if generation == id { sending = nil } }
            let outcome = await store.resumeCompletedUpload(review.target, confirmedRecipient: review.target.key.threadID,
                                                            permitted: permitted) { intent in
                await workspace.submitCompletedUpload(intent, review: review.target, scope: review.lease,
                                                      store: store, permitted: permitted)
            }
            if generation == id, currentAccount, !Task.isCancelled {
                result = outcome
                if case .attempt(_, .notSubmitted) = outcome,
                   workspace.hasCompletedUpload(review.target, in: store) {
                    result = nil
                    note = "未能校验旧上传；未提交消息。可在有效期内再次尝试。"
                }
            }
        }
    }

    private func clear() {
        generation = UUID()
        checking?.cancel()
        sending?.cancel()
        checking = nil
        sending = nil
        reusingUpload = false
        selected = nil
        result = nil
        note = nil
    }
}

@MainActor
private struct ReviewedTextRetryDriver: TextSubmissionDriver {
    let workspace: NativeWorkspace
    let store: DemoStore
    let reviewed: FailedTextRetry
    let scope: UUID
    let permitted: () -> Bool
    var account: String { workspace.account }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        await workspace.submitInteractiveTaskText(intent, scope: scope, store: store) {
            permitted() && store.ownsTextRetry(intent, reviewed: reviewed)
        }
    }
}

@MainActor
private struct LocalTextRetryPanel: View {
    struct Review: Identifiable {
        let target: FailedTextRetry
        let lease: UUID
        let recipientTitle: String
        var id: MessageKey { target.id }
    }

    let review: Review
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var task: Task<Void, Never>?
    @State private var result: FailedSendRetryResult?

    private var allowed: Bool {
        scene == .active && UIApplication.shared.isProtectedDataAvailable &&
            workspace.foregroundInboxScope(store: store) == review.lease
    }

    var body: some View {
        NavigationStack {
            Group {
                if allowed {
                    Form {
                        Section("收件会话") {
                            Text(verbatim: review.recipientTitle).font(.headline)
                            Text(verbatim: review.target.key.threadID).font(.caption).foregroundStyle(.secondary)
                        }
                        if result == nil, task == nil, store.failedTextRetry(review.target.key) != review.target {
                            Section { Text("原任务已不能重试。请返回任务列表核对。") }
                        } else if result == nil || result?.message != nil {
                            if let quote = review.target.context.quote, store.quoteOriginal(quote.key) == quote {
                                Section("原引用") { Text(verbatim: quote.body).lineLimit(6) }
                            }
                            if review.target.context.everyone {
                                Section { Label("这条消息将提及所有人", systemImage: "person.3") }
                            } else if !review.target.context.members.isEmpty {
                                Section("提及成员") {
                                    ForEach(review.target.context.members, id: \.id) { member in
                                        LabeledContent(member.displayName, value: member.id)
                                    }
                                }
                            }
                            Section("将发送的原文") {
                                Text(verbatim: review.target.body).textSelection(.enabled)
                            }
                        }
                        Section {
                            if let result, case .attempt(_, let phase) = result {
                                Label(phase == .accepted ? "微信已接受 · 待同步" : phase.title, systemImage: phase.symbol)
                            } else if task != nil {
                                ProgressView("正在提交新尝试…")
                            } else if store.failedTextRetry(review.target.key) == review.target {
                                Button {
                                    send()
                                } label: {
                                    Label("确认重试发送", systemImage: "paperplane")
                                        .frame(minHeight: 44)
                                }
                            }
                            if let message = result?.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                        } footer: {
                            Text("会为同一收件人创建一个新发送任务，原回执保留。若结果待确认，不会自动重试。")
                        }
                    }
                } else {
                    ContentUnavailableView("重试不可用", systemImage: "lock",
                                           description: Text("账号连接已变化，请返回任务列表。"))
                }
            }
            .navigationTitle("重试发送")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { dismiss() }.disabled(task != nil)
                }
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onChange(of: allowed) { _, valid in if !valid { task?.cancel() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in task?.cancel() }
        .onDisappear { task?.cancel() }
    }

    private func send() {
        guard task == nil, allowed, store.failedTextRetry(review.target.key) == review.target else { return }
        let driver = ReviewedTextRetryDriver(workspace: workspace, store: store, reviewed: review.target,
                                            scope: review.lease, permitted: { allowed })
        result = nil
        task = Task {
            defer { task = nil }
            let outcome = await store.submitReviewedTextRetry(review.target, confirmedRecipient: review.target.key.threadID,
                                                              permitted: { allowed }, using: driver)
            if allowed, !Task.isCancelled { result = outcome }
        }
    }
}

enum LocalDownloadRetryResult {
    typealias Copy = VerifiedStagedCopy

    case file(Copy)
    case preview(PicturePresentation)
    case pack(StickerPackDownloadStatus, Int?)
}

@MainActor
private struct LocalDownloadRetryPanel: View {
    let review: LocalDownloadRetry
    let workspace: NativeWorkspace
    let store: DemoStore
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var pending: Task<Void, Never>?
    @State private var token = UUID()
    @State private var result: LocalDownloadRetryResult?
    @State private var failed = false
    @State private var failureLog: DownloadDiagnostic?
    @State private var exporting: LocalDownloadRetryResult.Copy?

    private var allowed: Bool { scene == .active && workspace.permitsDownloadRetry(review, store: store) }

    var body: some View {
        NavigationStack {
            Group {
                if allowed {
                    Form {
                        Section("原下载任务") {
                            Label(review.subject.title, systemImage: "arrow.down.circle")
                                .font(.headline)
                            if let key = review.subject.key {
                                LabeledContent("会话", value: store.localConversationDisplayName(key.threadID))
                            } else if case .stickerPack(let pack) = review.subject {
                                LabeledContent("表情包 ID", value: pack)
                            }
                        }
                        controls
                    }
                } else {
                    ContentUnavailableView("此下载任务已不可用", systemImage: "lock",
                                           description: Text("原内容可能已撤回，或账号连接已变化。"))
                }
            }
            .navigationTitle("重新获取")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { clear(); dismiss() } } }
        }
        .sheet(item: $exporting) { copy in
            if allowed, copy.ready { VerifiedAttachmentExporter(file: copy.staging, exportURL: copy.url) { _ in exporting = nil } }
        }
        .onChange(of: allowed) { _, value in if !value { clear() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in clear() }
        .onDisappear { clear() }
    }

    @ViewBuilder private var controls: some View {
        Section {
            if let result {
                switch result {
                case .file(let copy):
                    Label("已校验，可保存", systemImage: "checkmark.circle").foregroundStyle(.teal)
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(copy.bytes), countStyle: .file))
                    Button("保存到「文件」") { if allowed, copy.ready { exporting = copy } }
                case .preview(let picture):
                    if let first = picture.images.first {
                        Image(decorative: first, scale: 1).resizable().scaledToFit()
                            .frame(maxHeight: 300)
                            .accessibilityLabel("已校验图片预览")
                    }
                    Text(picture.isAnimated ? "此处显示动图首帧。可从原消息播放。" : "已获取所选图片预览。")
                        .font(.footnote).foregroundStyle(.secondary)
                case .pack(let status, let count):
                    Text(status.title)
                    if let count { LabeledContent("已保存表情", value: String(count)) }
                    if status == .resumeAvailable || status == .notSubmitted { retryButton }
                    if let diagnostic = status.downloadDiagnostic { DownloadLogButton(diagnostic: diagnostic) }
                }
            } else if pending != nil {
                ProgressView("正在获取并校验…")
                Button("取消下载", role: .cancel) { clear() }
            } else {
                if failed {
                    Text("未取得这个版本。请确认来源、连接和存储空间后重试。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let failureLog { DownloadLogButton(diagnostic: failureLog) }
                }
                retryButton
            }
        } footer: {
            Text("只获取此任务的原版本。不发送消息，也不改变已读状态。")
        }
    }

    private var retryButton: some View {
        Button { start() } label: {
            Label("开始重试", systemImage: "arrow.clockwise")
                .frame(minHeight: 44)
        }
    }

    private func start() {
        guard pending == nil, allowed else { return }
        let request = UUID()
        token = request
        failed = false
        result = nil
        pending = Task {
            defer { if token == request { pending = nil } }
            do {
                let verified = try await workspace.retryDownload(review, store: store) { token == request && allowed }
                if token == request, !Task.isCancelled, allowed { result = verified }
            } catch {
                if token == request, !Task.isCancelled, allowed {
                    failed = true
                    failureLog = DownloadDiagnostic(.init(review.subject), error: error)
                }
            }
        }
    }

    private func clear() {
        token = UUID()
        pending?.cancel()
        pending = nil
        result = nil
        exporting = nil
        failed = false
    }
}

@MainActor
private struct LocalSendReceiptPanel<Destination: View>: View {
    @State var key: MessageKey
    let store: DemoStore
    let workspace: NativeWorkspace?
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var accessible: Bool {
        scene == .active && UIApplication.shared.isProtectedDataAvailable &&
            (workspace.map { $0.inbox === store && $0.phase == .connected } ?? true)
    }

    var body: some View {
        NavigationStack {
            Group {
                if accessible, let receipt = store.localSendReceipt(key) {
                    details(receipt)
                } else {
                    ContentUnavailableView("发送凭据不可查看", systemImage: "lock",
                                           description: Text("请核对当前账号和会话。"))
                }
            }
            .navigationTitle("发送凭据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .privacySensitive()
        .onChange(of: key) { copied = false }
    }

    private func details(_ receipt: LocalSendReceipt) -> some View {
        let row = receipt.task
        let origin = store.taskDestinations([(key, row.syncedKey)])[key]
        return Form {
            Section {
                Label(row.statusTitle, systemImage: row.statusSymbol)
                    .font(.headline)
                    .foregroundStyle(row.needsAttention ? Color.orange : Color.primary)
                LabeledContent("收件人", value: row.title)
                LabeledContent("类型", value: row.kind)
                LabeledContent("创建时间") {
                    Text(row.date, format: .dateTime.year().month().day().hour().minute().second())
                }
            } footer: {
                Text("微信接受、同步和对方已读是不同状态。查看凭据不会提交或重试发送。")
            }
            Section("本机任务") {
                Text(verbatim: receipt.operation).font(.footnote.monospaced())
                    .accessibilityLabel(AppLanguage.text("tasks.receipt.id", defaultValue: "本机任务 ID：\(receipt.operation)"))
                Button(copied ? AppLanguage.text("已复制任务 ID") : AppLanguage.text("复制任务 ID"), systemImage: "doc.on.doc") {
                    guard accessible, store.localSendReceipt(key)?.operation == receipt.operation else { return }
                    UIPasteboard.general.setItems([[UTType.plainText.identifier: receipt.operation]],
                                                  options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                    copied = true
                }
                LabeledContent("协议客户端 ID", value: String(receipt.protocolClientID)).monospacedDigit()
                if let id = receipt.serverID {
                    LabeledContent("微信确认的消息 ID", value: id).monospacedDigit()
                }
            }
            if receipt.original != nil || receipt.retry != nil || row.retryRecorded {
                Section("关联尝试") {
                    if let original = receipt.original { related(AppLanguage.text("查看原发送"), original) }
                    if let retry = receipt.retry { related(AppLanguage.text("查看重试任务"), retry) }
                    else if row.retryRecorded { Text("已另建重试；此任务的后续凭据暂不可查看。").foregroundStyle(.secondary) }
                }
            }
            if let (chat, anchor) = origin {
                Section {
                    NavigationLink {
                        if accessible, store.taskDestinations([(key, row.syncedKey)])[key]?.1 == anchor {
                            destination(chat, anchor)
                        } else {
                            ContentUnavailableView("原消息不可查看", systemImage: "scope")
                        }
                    } label: {
                        Label("定位原消息", systemImage: "scope")
                    }
                }
            }
        }
    }

    private func related(_ label: String, _ entry: LocalSendReceipt.Related) -> some View {
        Button {
            guard accessible, entry.key.threadID == key.threadID, store.localSendReceipt(entry.key) != nil else { return }
            key = entry.key
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                Text(verbatim: entry.operation).font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
struct LocalTaskCenter<Destination: View>: View {
    let store: DemoStore
    let workspace: NativeWorkspace?
    var downloadsOnly = false
    @ViewBuilder let destination: (Chat, MessageKey) -> Destination
    @Environment(\.scenePhase) private var scene
    @State private var pane = Pane.send
    @State private var pendingDownloads: [LocalDownloadTask] = []
    @State private var pendingReadFailed = false
    @State private var downloadRefresh = UUID()
    @State private var stopDownloads = false

    private var showingDownloads: Bool { downloadsOnly || pane == .download }
    private struct DownloadLoad: Equatable {
        let revision: UUID
        let refresh: UUID
        let policy: MediaDownloadPolicy
    }
    private var downloadLoad: DownloadLoad? {
        guard visible, showingDownloads, let workspace else { return nil }
        return .init(revision: workspace.downloadQueueRevision, refresh: downloadRefresh, policy: workspace.mediaPolicy)
    }
    @State private var sendScope = SendScope.all
    @State private var search = ""
    @State private var receipt: ReceiptRoute?
    @State private var limit = 24

    private struct ReceiptRoute: Identifiable {
        let key: MessageKey
        var id: MessageKey { key }
    }
    @State private var cancellationError: String?
    @State private var downloadReview: LocalDownloadRetry?
    @State private var sendRetryReview: SendRetryReview?
    private enum SendRetryReview: Identifiable {
        case text(LocalTextRetryPanel.Review)
        case file(LocalFileRetryPanel.Review)
        case visual(LocalVisualRetryPanel.Review)
        case voice(LocalVoiceRetryPanel.Route)

        var id: MessageKey {
            switch self {
            case .text(let review): review.target.key
            case .file(let review): review.target.key
            case .visual(let review): review.target.key
            case .voice(let route): route.anchor
            }
        }
    }
    private enum Pane: String, CaseIterable { case send = "发送", download = "下载" }
    private enum SendScope: String, CaseIterable {
        case all = "全部", attention = "待处理", pendingSync = "待同步", synced = "已同步"

        func includes(_ row: LocalSendTask) -> Bool {
            switch self {
            case .all: true
            case .attention: row.needsAttention
            case .pendingSync: row.awaitsSync
            case .synced: row.syncedKey != nil
            }
        }

        var emptyTitle: String {
            switch self {
            case .all: AppLanguage.text("暂无发送记录")
            case .attention: AppLanguage.text("没有待处理发送")
            case .pendingSync: AppLanguage.text("没有等待同步的发送")
            case .synced: AppLanguage.text("暂无已同步发送")
            }
        }
    }
    private var visible: Bool {
        scene == .active && (workspace.map { $0.phase == .connected && $0.inbox === store } ?? true)
    }

    var body: some View {
        Group {
            if visible {
                if !showingDownloads {
                    taskList.searchable(text: $search, prompt: "收件人、类型或完整任务 ID")
                } else {
                    taskList
                }
            } else {
                ContentUnavailableView("任务不可查看", systemImage: "lock",
                                       description: Text("请返回当前账号并重新打开任务中心。"))
            }
        }
        .navigationTitle(downloadsOnly ? "下载中心" : "本机任务")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: downloadLoad) {
            guard downloadLoad != nil, let workspace else {
                pendingDownloads = []
                pendingReadFailed = false
                return
            }
            do {
                let pending = try await workspace.downloadCenterPending(in: store)
                guard !Task.isCancelled, visible, showingDownloads else { return }
                pendingDownloads = pending
                pendingReadFailed = false
            } catch {
                guard !Task.isCancelled, visible, showingDownloads else { return }
                pendingReadFailed = true
            }
        }
        .alert("停止本轮自动下载？", isPresented: $stopDownloads) {
            Button("停止", role: .destructive) {
                if visible { workspace?.cancelAutomaticMedia() }
            }
            Button("继续下载", role: .cancel) {}
        } message: {
            Text("取消本轮排队和正在运行的自动下载。不删除已下载文件，也不影响后来收到的新媒体。")
        }
        .onChange(of: pane) { search = ""; limit = 24 }
        .onChange(of: sendScope) { limit = 24 }
        .onChange(of: search) { limit = 24 }
        .onChange(of: visible) {
            if !visible {
                cancellationError = nil
                receipt = nil
                search = ""
                downloadReview = nil
                if scene == .background || workspace?.inbox !== store { sendRetryReview = nil }
            }
        }
        .sheet(item: $receipt) { route in
            LocalSendReceiptPanel(key: route.key, store: store, workspace: workspace, destination: destination)
        }
        .sheet(item: $downloadReview) { review in
            if let workspace { LocalDownloadRetryPanel(review: review, workspace: workspace, store: store) }
        }
        .sheet(item: $sendRetryReview) { review in
            if let workspace {
                switch review {
                case .text(let review): LocalTextRetryPanel(review: review, workspace: workspace, store: store)
                case .file(let review): LocalFileRetryPanel(review: review, workspace: workspace, store: store)
                case .visual(let review): LocalVisualRetryPanel(review: review, workspace: workspace, store: store)
                case .voice(let route): LocalVoiceRetryPanel(route: route, workspace: workspace, store: store)
                }
            }
        }
        .alert("未完成任务操作", isPresented: Binding(get: { cancellationError != nil },
                                                  set: { if !$0 { cancellationError = nil } })) {
            Button(AppLanguage.text("好"), role: .cancel) { cancellationError = nil }
        } message: {
            if let cancellationError { Text(cancellationError) }
        }
    }

    private var taskList: some View {
        List {
            if !downloadsOnly {
                Section {
                    Picker("任务类型", selection: $pane) {
                        ForEach(Pane.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("任务类型")
                } footer: {
                    Text(workspace == nil ? AppLanguage.text("离线演示只记录本机发送。") : AppLanguage.text("查看任务不会发送、重新下载或标记消息已读。"))
                }
            }
            if !showingDownloads { sends } else { downloads }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder private var sends: some View {
        let query = LocalSendLookup(search)
        let rows = store.localSendTasks().filter { (query.isExactOperation || sendScope.includes($0)) && query.matches($0) }
        let page = rows.prefix(limit)
        let origins = store.taskDestinations(page.map { ($0.key, $0.syncedKey) })
        if let progress = workspace?.diskFileProgress {
            Section("大文件与原始媒体") {
                if progress.isDeterminate {
                    ProgressView(value: Double(progress.bytes), total: Double(progress.total)) { Text(progress.title) }
                } else { ProgressView(progress.title) }
            }
        }
        if let voice = store.voiceSendProgress, voice.total > 1 {
            Section("分段语音") {
                ProgressView(value: Double(voice.confirmed), total: Double(voice.total)) {
                    Text(AppLanguage.text("tasks.voice.confirmed", defaultValue: "已确认 \(voice.confirmed)/\(voice.total) 段"))
                }
            }
        }
        Section {
            if workspace != nil {
                let occupied = store.occupiedSendSlots
                LabeledContent(AppLanguage.text("未结清发送"), value: "\(occupied) / \(DemoStore.sendSlotLimit)")
                    .foregroundStyle(occupied >= DemoStore.sendSlotLimit ? Color.orange : Color.secondary)
                    .font(.footnote)
            }
            Picker("发送状态", selection: $sendScope) {
                ForEach(SendScope.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(query.isExactOperation)
            if query.isExactOperation {
                Label("按完整任务 ID 查询，不限状态", systemImage: "number").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(page) { row in
                sendRow(row, origin: origins[row.key])
            }
            if rows.count > limit { Button("显示更多") { limit += 24 } }
            if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? sendScope.emptyTitle : AppLanguage.text("没有匹配的发送记录"),
                                       systemImage: query.isEmpty ? "paperplane" : "magnifyingglass")
            }
        } header: { Text("发送记录") } footer: {
            Text("长按任务可核对发送凭据。向左轻扫可取消未提交文字，或重试明确失败且能核验原内容的任务。")
        }
    }

    private func cancelQueuedSend(_ row: LocalSendTask) {
        guard visible else { return }
        guard let target = store.queuedTextCancellation(row.key, in: row.key.threadID) else {
            cancellationError = QueuedTextCancellationResult.noLongerQueued.failureMessage
            return
        }
        cancellationError = store.cancelQueuedText(target, confirmedThread: row.key.threadID).failureMessage
    }

    @ViewBuilder private func sendRow(_ row: LocalSendTask, origin: (Chat, MessageKey)?) -> some View {
        let content = Group {
            if let (chat, key) = origin {
                NavigationLink { destination(chat, key) } label: { sendLabel(row) }
                    .accessibilityHint("定位原消息，不标记已读")
            } else { sendLabel(row) }
        }
        .contextMenu {
            Button("查看发送凭据", systemImage: "doc.text.magnifyingglass") { openReceipt(row.key) }
        }
        .accessibilityAction(named: Text("查看发送凭据")) { openReceipt(row.key) }
        if row.phase == .queued {
            content
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { cancelQueuedSend(row) } label: {
                        Label("取消发送", systemImage: "xmark.circle")
                    }
                }
                .accessibilityAction(named: Text("取消待提交发送")) { cancelQueuedSend(row) }
        } else if workspace != nil, !row.retryRecorded, row.mediaKind == "text" || row.mediaKind == "reply",
                  row.phase == .notSubmitted || row.phase == .rejected,
                  store.failedTextRetry(row.key) != nil {
            content.swipeActions(allowsFullSwipe: false) {
                Button { prepareRetry(row) } label: { Label("重试发送", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("核对并重试发送")) { prepareRetry(row) }
        } else if workspace != nil, !row.retryRecorded, row.mediaKind == "file",
                  row.phase == .notSubmitted || row.phase == .rejected, store.failedFileRetry(row.key) != nil {
            content.swipeActions(allowsFullSwipe: false) {
                Button { prepareRetry(row) } label: { Label("重试文件", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("选择原文件并重试")) { prepareRetry(row) }
        } else if workspace != nil, !row.retryRecorded, row.mediaKind == "image",
                  row.phase == .notSubmitted || row.phase == .rejected, store.failedPictureRetry(row.key) != nil {
            content.swipeActions(allowsFullSwipe: false) {
                Button { prepareRetry(row) } label: { Label("重试图片", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("选择原图片并重试")) { prepareRetry(row) }
        } else if workspace != nil, !row.retryRecorded, row.mediaKind == "video",
                  row.phase == .notSubmitted || row.phase == .rejected, store.failedVideoRetry(row.key) != nil {
            content.swipeActions(allowsFullSwipe: false) {
                Button { prepareRetry(row) } label: { Label("重试视频", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("选择原视频并重试")) { prepareRetry(row) }
        } else if workspace != nil, !row.retryRecorded, row.mediaKind == "voice", store.failedVoiceRetry(row.key) != nil {
            content.swipeActions(allowsFullSwipe: false) {
                Button { prepareRetry(row) } label: { Label("续发语音", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("核对并续发语音")) { prepareRetry(row) }
        } else {
            content
        }
    }

    private func openReceipt(_ key: MessageKey) {
        guard visible, UIApplication.shared.isProtectedDataAvailable, store.localSendReceipt(key) != nil else { return }
        receipt = .init(key: key)
    }

    private func prepareRetry(_ row: LocalSendTask) {
        guard visible, let workspace, let scope = workspace.foregroundInboxScope(store: store) else { return }
        let title = store.localConversationDisplayName(row.key.threadID)
        if let review = store.failedVoiceRetry(row.key) {
            sendRetryReview = .voice(.init(anchor: row.key, review: review, lease: scope))
        } else if let reviewed = store.failedFileRetry(row.key) {
            sendRetryReview = .file(.init(target: reviewed, lease: scope, recipientTitle: title))
        } else if let reviewed = store.failedPictureRetry(row.key) {
            sendRetryReview = .visual(.init(target: .picture(reviewed), lease: scope, recipientTitle: title))
        } else if let reviewed = store.failedVideoRetry(row.key) {
            sendRetryReview = .visual(.init(target: .video(reviewed), lease: scope, recipientTitle: title))
        } else if let reviewed = store.failedTextRetry(row.key) {
            sendRetryReview = .text(.init(target: reviewed, lease: scope, recipientTitle: title))
        } else {
            cancellationError = FailedSendRetryResult.noLongerEligible.message
        }
    }

    private func sendLabel(_ row: LocalSendTask) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: row.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(row.kind).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                Label(row.statusTitle, systemImage: row.statusSymbol)
                    .font(.caption.weight(.medium)).foregroundStyle(row.needsAttention ? Color.orange : Color.secondary)
                Text(row.date, format: .dateTime.month().day().hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var downloads: some View {
        let rows = workspace?.localDownloadTasks(for: store, pending: pendingDownloads) ?? []
        let page = rows.prefix(limit)
        let origins = store.taskDestinations(page.compactMap { row in row.id.key.map { ($0, nil) } })
        if let workspace {
            Section("自动下载状态") {
                if workspace.mediaQueueBlockedAccount == workspace.account {
                    Label("本机存储暂时不可读，待办仍保留", systemImage: "externaldrive.badge.exclamationmark")
                    Button("重试队列") { workspace.retryAutomaticMediaQueue(); downloadRefresh = UUID() }
                } else if pendingReadFailed {
                    Label("暂时无法读取待办", systemImage: "exclamationmark.circle")
                    Button("重新读取") { downloadRefresh = UUID() }
                } else if workspace.pausesAutomaticMediaForCall {
                    Label("通话期间暂停预取", systemImage: "phone")
                } else if workspace.mediaPolicy.visiblePolicy.mode == .off {
                    Label("仅手动下载", systemImage: "hand.tap")
                } else if !workspace.mediaPolicy.visiblePolicy.allows(workspace.mediaNetwork, foreground: true) {
                    Label(workspace.mediaPolicy.mode == .any ? "等待可用网络（非低数据模式）" : "等待 Wi-Fi（非低数据模式）", systemImage: "wifi.slash")
                } else if rows.contains(where: { $0.phase == .limited }) {
                    Label("部分附件超过本次连接的剩余额度", systemImage: "pause.circle")
                } else if workspace.mediaPolicy.mode == .any {
                    Label("前台自动下载（含蜂窝流量）", systemImage: "antenna.radiowaves.left.and.right")
                } else {
                    Label("前台 Wi-Fi 自动下载", systemImage: "wifi")
                }
                if workspace.automaticMediaActivity.active != nil || workspace.automaticMediaWaiting > 0 ||
                    !pendingDownloads.isEmpty {
                    Button("停止本轮自动下载", role: .destructive) { stopDownloads = true }
                }
            }
        }
        Section {
            ForEach(page) { row in
                downloadRow(row, origin: row.id.key.flatMap { origins[$0] })
            }
            if rows.count > limit { Button("显示更多") { limit += 24 } }
            if rows.isEmpty { ContentUnavailableView("本次连接没有下载任务", systemImage: "arrow.down.circle") }
        } header: { Text("本次连接") } footer: {
            Text("显示正在处理的任务、队列中的前一批待办和本次连接的近期记录。轻扫可手动获取或重试；点有会话的记录可跳回消息。")
        }
    }

    @ViewBuilder private func downloadRow(_ row: LocalDownloadTask, origin: (Chat, MessageKey)?) -> some View {
        let content = Group {
            if let (chat, anchor) = origin {
                NavigationLink { destination(chat, anchor) } label: {
                    downloadLabel(row, conversation: store.currentTitle(chat))
                }
            } else {
                downloadLabel(row, conversation: nil)
            }
        }
        if row.phase.retryable || row.phase == .queued {
            content.swipeActions(allowsFullSwipe: false) {
                Button { reviewRetry(row) } label: { Label(row.phase == .queued ? "立即下载" : "重新获取", systemImage: "arrow.clockwise") }
                    .tint(.teal)
            }
            .accessibilityAction(named: Text("重新获取原版本")) { reviewRetry(row) }
            if row.phase == .unavailable {
                DownloadLogButton(diagnostic: row.diagnostic ?? DownloadDiagnostic(task: row))
            }
        } else { content }
    }

    private func reviewRetry(_ row: LocalDownloadTask) {
        guard visible else { return }
        downloadReview = workspace?.reviewDownloadRetry(row, store: store, pending: pendingDownloads)
    }

    private func downloadStatus(_ row: LocalDownloadTask) -> String {
        switch row.diagnostic?.failure.code {
        case .expired: return AppLanguage.text("来源已过期")
        case .integrity: return AppLanguage.text("校验失败")
        case .unsupported: return AppLanguage.text("格式不支持")
        case .noSource: return AppLanguage.text("没有可用来源")
        case .busy: return AppLanguage.text("暂忙")
        case .timeout: return AppLanguage.text("下载超时")
        case .transport: return AppLanguage.text("连接失败")
        case .storage: return AppLanguage.text("本机存储不可用")
        case .blockedAddress: return AppLanguage.text("来源地址不可用")
        default: return row.phase.title
        }
    }

    private func downloadLabel(_ row: LocalDownloadTask, conversation: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.id.title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Label(downloadStatus(row), systemImage: row.phase.symbol).font(.caption).foregroundStyle(.secondary)
            }
            if let conversation { Text(verbatim: conversation).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            if case .receiving(let n, let total) = row.phase, total > 0 {
                ProgressView(value: Double(n), total: Double(total)).accessibilityLabel("下载进度")
            }
        }
        .padding(.vertical, 4)
    }
}
#endif
