import CoreLocation
import MapKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MomentVisibilityMode: String, CaseIterable, Identifiable {
    case friends
    case onlyMe
    case visibleTo
    case hiddenFrom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .friends: "公开"
        case .onlyMe: "私密"
        case .visibleTo: "部分可见"
        case .hiddenFrom: "不给谁看"
        }
    }
    var subtitle: String {
        switch self {
        case .friends: "所有朋友可见"
        case .onlyMe: "仅自己可见"
        case .visibleTo: "选中的标签和联系人可见"
        case .hiddenFrom: "选中的标签和联系人不可见"
        }
    }
    var wireValue: String {
        switch self {
        case .friends: "friends"
        case .onlyMe: "only_me"
        case .visibleTo: "visible_to"
        case .hiddenFrom: "hidden_from"
        }
    }
}

struct MomentDraftLocation: Equatable, Identifiable {
    let id: String
    let city: String
    let poiName: String
    let poiAddress: String
    let country: String
    let latitude: Double
    let longitude: Double
    let classifyID: String
    let classifyType: Int32

    var displayLabel: String {
        let trimmedCity = city.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPoi = poiName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCity.isEmpty && !trimmedPoi.isEmpty && trimmedCity != trimmedPoi {
            return "\(trimmedCity) · \(trimmedPoi)"
        }
        return trimmedPoi.isEmpty ? trimmedCity : trimmedPoi
    }
}

/// Session-only draft. No picker selection is uploaded until explicit confirmation.
struct MomentDraft {
    var text = ""
    var media: [MomentDraftMedia] = []
    var shareCard: MomentDraftShareCard? = nil
    var visibility: MomentVisibilityMode = .friends
    var visibleTagIDs: Set<UInt32> = []
    var visibleUserIDs: Set<String> = []
    var hiddenTagIDs: Set<UInt32> = []
    var hiddenUserIDs: Set<String> = []
    var remindUserIDs: Set<String> = []
    var location: MomentDraftLocation? = nil

    var locationSummary: String {
        location?.displayLabel ?? "不附带位置"
    }

    var imageCount: Int { media.filter { !$0.isVideo }.count }
    var videoCount: Int { media.filter(\.isVideo).count }
    var kind: MomentCompositionKind {
        .classify(text: text, images: imageCount, videos: videoCount, shareCard: shareCard)
    }
    var byteCount: Int { media.reduce(0) { $0 + $1.byteCount } }
    var validation: MomentPublishValidation {
        .evaluate(text: text, images: imageCount, videos: videoCount, totalMediaBytes: byteCount, shareCard: shareCard)
    }
    var audienceError: String? {
        switch visibility {
        case .visibleTo where visibleTagIDs.isEmpty && visibleUserIDs.isEmpty:
            return "请至少选择一个可见的标签或联系人。"
        case .hiddenFrom where hiddenTagIDs.isEmpty && hiddenUserIDs.isEmpty:
            return "请至少选择一个不可见的标签或联系人。"
        default:
            return nil
        }
    }

    func visibilitySummary(store: DemoStore?) -> String {
        switch visibility {
        case .friends: return "公开（所有朋友）"
        case .onlyMe: return "仅自己"
        case .visibleTo:
            return "部分可见 · \(audienceDetail(tagIDs: visibleTagIDs, userIDs: visibleUserIDs, store: store))"
        case .hiddenFrom:
            return "不给谁看 · \(audienceDetail(tagIDs: hiddenTagIDs, userIDs: hiddenUserIDs, store: store))"
        }
    }

    func remindSummary(store: DemoStore?) -> String {
        if visibility == .onlyMe { return "仅自己不可提醒" }
        guard !remindUserIDs.isEmpty else { return "不提醒" }
        let names = remindUserIDs.sorted().prefix(2).map { id in
            store?.currentTitle(.init(id: id, title: id, symbol: "person.fill", tint: 0, group: false)) ?? id
        }
        if remindUserIDs.count <= 2 {
            return names.joined(separator: "、")
        }
        return "\(names.joined(separator: "、")) 等 \(remindUserIDs.count) 人"
    }

    private func audienceDetail(tagIDs: Set<UInt32>, userIDs: Set<String>, store: DemoStore?) -> String {
        let tagNames = (store?.contactLabels() ?? []).filter { tagIDs.contains($0.id) }.map(\.name)
        var parts: [String] = []
        if !tagIDs.isEmpty {
            parts.append(tagNames.isEmpty ? "\(tagIDs.count) 个标签" : tagNames.prefix(2).joined(separator: "、") + (tagNames.count > 2 ? " 等\(tagIDs.count)个标签" : ""))
        }
        if !userIDs.isEmpty {
            parts.append("\(userIDs.count) 位联系人")
        }
        return parts.isEmpty ? "未选择" : parts.joined(separator: " + ")
    }

    static func makeClientId() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
struct MomentDraftMedia: Identifiable {
    enum Payload { case image(OutgoingPicture, firstFrameOnly: Bool), video(OutgoingVideo) }
    let id = UUID()
    let payload: Payload
    var isVideo: Bool { if case .video = payload { true } else { false } }
    var byteCount: Int {
        switch payload { case .image(let p, _): p.jpeg.count; case .video(let v): v.movie.count + v.poster.count }
    }
    var thumbnail: UIImage? {
        switch payload {
        case .image(let p, _): PickedPhoto.reviewThumbnail(p.jpeg).map { UIImage(cgImage: $0) }
        case .video(let v): UIImage(data: v.poster)
        }
    }
    var caption: String {
        switch payload {
        case .image(_, let firstFrame): firstFrame ? "图片（动图首帧）" : "图片"
        case .video(let v): "视频 · \(v.seconds)秒"
        }
    }
}

@MainActor
struct MomentComposer: View {
    let workspace: NativeWorkspace
    @Binding var draft: MomentDraft
    let ledger: MomentsSubmissionLedger
    let ledgerAvailable: Bool
    let hasPendingPublish: Bool
    let onPublished: (MomentsSnapshot?, MomentPost?) async -> Bool
    let onPendingChanged: () -> Void
    let onReconcilePending: () async -> Void
    let onNotice: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var selection: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var publishing = false
    @State private var work: Task<Void, Never>?
    @State private var publishTask: Task<Void, Never>?
    @State private var issue: String?
    @State private var confirmDiscard = false
    @State private var confirmPublish = false
    @State private var showingVisibility = false
    @State private var showingLocation = false
    @State private var showingMentions = false
    @State private var showingShareCard = false
    private let itemLimit = 9
    private let byteLimit = 64 * 1024 * 1024

    private var connected: Bool { workspace.phase == .connected && workspace.appInForeground && scene == .active }
    private var canPublish: Bool {
        connected && ledgerAvailable && !hasPendingPublish && !importing && !publishing && draft.validation.isReady && draft.audienceError == nil
    }
    private var remainingSelectionSlots: Int {
        if draft.videoCount > 0 || draft.shareCard != nil { return 0 }
        return max(0, itemLimit - draft.media.count)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ZStack(alignment: .topLeading) {
                        if draft.text.isEmpty {
                            Text("这一刻的想法…").foregroundStyle(.tertiary).padding(.top, 12).padding(.leading, 5)
                        }
                        TextEditor(text: $draft.text).frame(minHeight: 180)
                            .scrollContentBackground(.hidden).accessibilityLabel("朋友圈正文")
                            .disabled(publishing)
                    }
                    HStack {
                        if let card = draft.shareCard {
                            Text("\(card.kind.title) · 分享卡片").font(.subheadline)
                        } else {
                            Text("\(draft.kind.rawValue) · \(draft.media.count) 项媒体").font(.subheadline)
                        }
                        Spacer()
                        Text("\(draft.text.utf8.count) / 16384 字节")
                            .font(.caption).foregroundStyle(draft.text.utf8.count > 16384 ? .red : .secondary)
                    }
                    if let card = draft.shareCard {
                        shareCardPreview(card)
                    }
                    if !draft.media.isEmpty { mediaGrid }
                    if draft.shareCard == nil {
                        PhotosPicker(selection: $selection, maxSelectionCount: max(1, remainingSelectionSlots),
                                     selectionBehavior: .ordered,
                                     matching: draft.imageCount > 0 ? .images : .any(of: [.images, .videos]),
                                     preferredItemEncoding: .current) {
                            Label(draft.imageCount > 0 ? "继续添加图片（最多 9 张）" : "添加图片或视频",
                                  systemImage: "plus.rectangle.on.rectangle")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .modifier(MomentComposerGlass())
                        .disabled(importing || publishing || remainingSelectionSlots == 0)
                    }
                    if draft.media.isEmpty {
                        Button {
                            showingShareCard = true
                        } label: {
                            Label(draft.shareCard == nil ? "添加链接 / 视频号 / 音乐卡片" : "编辑分享卡片",
                                  systemImage: draft.shareCard?.symbolName ?? "rectangle.stack.badge.plus")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .modifier(MomentComposerGlass())
                        .disabled(importing || publishing)
                    }
                    if importing { ProgressView("正在本机准备素材，不会上传…") }
                    if publishing { ProgressView("正在提交朋友圈…") }
                    if let validationMessage = draft.validation.message, draft.validation != .empty {
                        Text(verbatim: validationMessage).font(.footnote).foregroundStyle(.orange)
                    }
                    if let audienceError = draft.audienceError {
                        Text(verbatim: audienceError).font(.footnote).foregroundStyle(.orange)
                    }
                    if hasPendingPublish {
                        Text("当前账号有一次发布结果尚待核对，已暂停新发表；请先在微信确认后到朋友圈列表解除锁定。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if !ledgerAvailable {
                        Text("操作记录不可用，已停用发表功能。").font(.footnote).foregroundStyle(.red)
                    }
                    if let issue { Text(verbatim: issue).font(.footnote).foregroundStyle(.orange).textSelection(.enabled) }
                    audienceCard
                    Text("支持纯文字、1–9 张图片（可配文字）、单个视频（可配文字），以及网页链接、公众号文章、视频号、音乐与听一听卡片。草稿仅保留在当前账号会话中，仅在点击确认发表后提交一次，结果不明不会自动重发。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("清空草稿", role: .destructive) { confirmDiscard = true }
                        .disabled(importing || publishing || draft.kind == .empty)
                }.padding(20)
            }
            .navigationTitle("编辑朋友圈")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() }.disabled(publishing) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发表") { confirmPublish = true }
                        .disabled(!canPublish)
                        .accessibilityHint("确认后将提交一次朋友圈")
                }
            }
            .confirmationDialog("清空当前草稿？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("清空文字和媒体", role: .destructive) { draft = MomentDraft(); issue = nil }
            }
            .confirmationDialog("只发表一次这条朋友圈？", isPresented: $confirmPublish, titleVisibility: .visible) {
                Button("确认发表") {
                    publishTask?.cancel()
                    publishTask = Task { await submitPublish() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                let remindNote = draft.visibility != .onlyMe && !draft.remindUserIDs.isEmpty ? " · 提醒 \(draft.remindUserIDs.count) 人" : ""
                let locationNote = draft.location.map { " · 位置：\($0.displayLabel)" } ?? ""
                Text("可见范围：\(draft.visibilitySummary(store: workspace.messageInboxForDisplay))\(locationNote)\(remindNote) · 类型：\(draft.kind.rawValue)。提交一次，结果不明时不会自动重发。")
            }
            .sheet(isPresented: $showingVisibility) {
                MomentVisibilitySheet(workspace: workspace, draft: $draft)
            }
            .sheet(isPresented: $showingLocation) {
                MomentLocationPickerSheet(selected: $draft.location)
            }
            .sheet(isPresented: $showingMentions) {
                MomentMentionPickerSheet(workspace: workspace, selectedIDs: $draft.remindUserIDs)
            }
            .sheet(isPresented: $showingShareCard) {
                MomentShareCardSheet(card: $draft.shareCard)
            }
            .onChange(of: draft.visibility) { (_: MomentVisibilityMode, mode: MomentVisibilityMode) in
                if mode == .onlyMe { draft.remindUserIDs = [] }
            }
        }
        .onChange(of: selection) { _, items in
            guard !items.isEmpty, !importing, !publishing else { return }
            work?.cancel()
            work = Task { await importSelection(items) }
        }
        .onDisappear {
            work?.cancel(); work = nil
            publishTask?.cancel(); publishTask = nil
        }
    }

    @ViewBuilder
    private func shareCardPreview(_ card: MomentDraftShareCard) -> some View {
        HStack(spacing: 12) {
            Image(systemName: card.symbolName)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 48, height: 48)
                .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(card.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text(card.displaySubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("移除", role: .destructive) {
                draft.shareCard = nil
            }
            .font(.caption)
            .buttonStyle(.bordered)
            .disabled(publishing)
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var audienceCard: some View {
        VStack(spacing: 0) {
            Button {
                showingVisibility = true
            } label: {
                HStack {
                    Label("谁可以看", systemImage: "person.crop.circle")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 12)
                    Text(draft.visibilitySummary(store: workspace.messageInboxForDisplay))
                        .foregroundStyle(draft.audienceError == nil ? Color.secondary : Color.orange)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 14)
            }
            .disabled(publishing)
            Divider()
            Button {
                showingLocation = true
            } label: {
                HStack {
                    Label("所在位置", systemImage: "mappin.and.ellipse")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 12)
                    Text(draft.locationSummary)
                        .foregroundStyle(draft.location == nil ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 14)
            }
            .disabled(publishing)
            Divider()
            Button {
                showingMentions = true
            } label: {
                HStack {
                    Label("提醒谁看", systemImage: "at")
                        .foregroundStyle(draft.visibility == .onlyMe ? .secondary : .primary)
                    Spacer(minLength: 12)
                    Text(draft.remindSummary(store: workspace.messageInboxForDisplay))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 14)
            }
            .disabled(publishing || draft.visibility == .onlyMe)
        }
        .padding(.horizontal, 16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private var mediaGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 8) {
            ForEach(Array(draft.media.enumerated()), id: \.element.id) { index, item in
                VStack(spacing: 4) {
                    ZStack(alignment: .bottomTrailing) {
                        GeometryReader { size in
                            if let image = item.thumbnail {
                                Image(uiImage: image).resizable().scaledToFill()
                                    .frame(width: size.size.width, height: size.size.height).clipped()
                            }
                        }.aspectRatio(1, contentMode: .fit).background(.secondary.opacity(0.08))
                        if item.isVideo { Image(systemName: "play.circle.fill").foregroundStyle(.white).padding(6) }
                    }.clipShape(RoundedRectangle(cornerRadius: 10))
                    Text("\(index + 1) · \(item.caption)").font(.caption2).lineLimit(1)
                }
                .contextMenu {
                    Button("向前移动", systemImage: "arrow.left") { move(item.id, by: -1) }.disabled(index == 0 || importing || publishing)
                    Button("向后移动", systemImage: "arrow.right") { move(item.id, by: 1) }.disabled(index + 1 == draft.media.count || importing || publishing)
                    Button("移除", systemImage: "trash", role: .destructive) { draft.media.removeAll { $0.id == item.id } }.disabled(importing || publishing)
                }
                .accessibilityLabel("第\(index + 1)项，\(item.caption)，长按可移动或移除")
            }
        }
    }
    private func move(_ id: UUID, by offset: Int) {
        guard !importing, let index = draft.media.firstIndex(where: { $0.id == id }),
              draft.media.indices.contains(index + offset) else { return }
        draft.media.swapAt(index, index + offset)
    }
    private func importSelection(_ items: [PhotosPickerItem]) async {
        importing = true; issue = nil
        let account = workspace.account, lease = workspace.lease
        defer { importing = false; selection = []; work = nil }
        for item in items.prefix(max(0, itemLimit - draft.media.count)) {
            do {
                try Task.checkCancellation()
                let media: MomentDraftMedia
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let picked = try await item.loadTransferable(type: PickedVideo.self) else { throw VideoChoiceError.unsupported }
                    // Do not retain the large provider source after preparation.
                    let video = try OutgoingVideo(movie: picked.payload.movie, poster: picked.payload.poster, seconds: picked.payload.seconds)
                    media = .init(payload: .video(video))
                } else {
                    guard let picked = try await item.loadTransferable(type: PickedPhoto.self) else { throw PhotoImportError.unsupported }
                    media = .init(payload: .image(picked.picture, firstFrameOnly: picked.firstFrameOnly))
                }
                guard !Task.isCancelled, workspace.lease == lease, workspace.account == account else { return }
                if media.isVideo && (draft.imageCount > 0 || draft.videoCount > 0) {
                    issue = "单条朋友圈仅支持 1 个视频，且不可与图片混发，未加入其余视频。"
                    return
                }
                if !media.isVideo && draft.videoCount > 0 {
                    issue = "已选择视频，不可再添加图片。"
                    return
                }
                guard draft.byteCount + media.byteCount <= byteLimit else { issue = "已达草稿64 MB上限，未加入其余素材。"; return }
                draft.media.append(media)
            } catch {
                guard !Task.isCancelled, workspace.lease == lease, workspace.account == account else { return }
                issue = "部分素材无法准备，已保留成功加入的项目；可重新选择失败项。"
            }
        }
    }

    private func submitPublish() async {
        guard canPublish else { return }
        publishing = true
        issue = nil
        defer { publishing = false; publishTask = nil }
        let account = workspace.account
        let lease = workspace.lease
        let operation = UUID()
        let clientId = MomentDraft.makeClientId()
        let record = MomentsPending(
            id: operation,
            account: account,
            post: "publish:\(clientId)",
            kind: "publish",
            createdAt: .now,
            contentDigest: MomentsPending.contentDigest(for: draft.text),
            mediaCount: draft.shareCard != nil ? 0 : draft.media.count,
            hasShareCard: draft.shareCard != nil
        )
        do {
            try ledger.reserve(record)
            onPendingChanged()
        } catch {
            issue = "无法保存发布操作记录，未提交。"
            onPendingChanged()
            return
        }
        do {
            let reply = try await workspace.publishMoment(draft: draft, operation: operation, clientId: clientId)
            guard let outcome = reply.momentsPublishOutcome else { throw NativeIssue.invalidReply }
            if outcome.canFinishSubmission(archivePersisted: false) {
                try? ledger.finish(operation, account: account)
                onPendingChanged()
            }
            guard workspace.account == account, workspace.lease == lease else { return }
            var archivePersisted = false
            if reply.moments != nil || reply.momentPost != nil {
                archivePersisted = await onPublished(reply.moments, reply.momentPost)
            }
            guard workspace.account == account, workspace.lease == lease else { return }
            if outcome.status == "accepted" {
                try? ledger.finish(operation, account: account)
                onPendingChanged()
                let message = outcome.userMessage(archivePersisted: archivePersisted)
                draft = MomentDraft()
                onNotice(message)
                dismiss()
                return
            }
            if outcome.status == "accepted_sync_pending", let postId = outcome.postId {
                try? ledger.updateExpectedPostId(operation, account: account, postId: postId)
                onPendingChanged()
            }
            if outcome.status == "accepted_sync_pending" || outcome.status == "needs_review" {
                await onReconcilePending()
                guard workspace.account == account, workspace.lease == lease else { return }
                let stillPending = (try? ledger.read().contains { $0.id == operation && $0.account == account }) ?? true
                if !stillPending {
                    let publishedMatched = workspace.momentsFeed.snapshot?.posts.contains {
                        record.matchesPublishedPost($0, ownAccount: account)
                    } ?? false
                    if publishedMatched || outcome.status == "accepted_sync_pending" {
                        draft = MomentDraft()
                        dismiss()
                        return
                    }
                    issue = "已向微信核对：该朋友圈未发出，已解除锁定（未自动重发）。"
                    return
                }
            }
            let message = outcome.userMessage(archivePersisted: archivePersisted)
            issue = message
            if outcome.status != "not_submitted" && outcome.status != "rejected" {
                onNotice(message)
            }
        } catch {
            if workspace.account == account {
                await onReconcilePending()
                guard workspace.account == account, workspace.lease == lease else { return }
                let stillPending = (try? ledger.read().contains { $0.id == operation && $0.account == account }) ?? true
                if !stillPending {
                    let publishedMatched = workspace.momentsFeed.snapshot?.posts.contains {
                        record.matchesPublishedPost($0, ownAccount: account)
                    } ?? false
                    if publishedMatched {
                        draft = MomentDraft()
                        dismiss()
                        return
                    }
                    issue = "已向微信核对：该朋友圈未发出，已解除锁定（未自动重发）。"
                    return
                }
                onPendingChanged()
                let message = "连接或结果读取失败，暂未能联系微信核对；已锁定发布入口，不会自动重发。"
                issue = message
                onNotice(message)
            }
        }
    }
}
private struct MomentComposerGlass: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) { content.buttonStyle(.glass) }
        else { content.buttonStyle(.bordered) }
    }
}

@MainActor
private struct MomentVisibilitySheet: View {
    let workspace: NativeWorkspace
    @Binding var draft: MomentDraft
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var refreshing = false

    private var store: DemoStore? { workspace.messageInboxForDisplay }

    private var selectedTagBinding: Binding<Set<UInt32>> {
        Binding(
            get: { draft.visibility == .hiddenFrom ? draft.hiddenTagIDs : draft.visibleTagIDs },
            set: { newValue in
                if draft.visibility == .hiddenFrom { draft.hiddenTagIDs = newValue }
                else { draft.visibleTagIDs = newValue }
            }
        )
    }

    private var selectedUserBinding: Binding<Set<String>> {
        Binding(
            get: { draft.visibility == .hiddenFrom ? draft.hiddenUserIDs : draft.visibleUserIDs },
            set: { newValue in
                if draft.visibility == .hiddenFrom { draft.hiddenUserIDs = newValue }
                else { draft.visibleUserIDs = newValue }
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section("可见范围") {
                    ForEach(MomentVisibilityMode.allCases) { mode in
                        Button {
                            draft.visibility = mode
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mode.title).foregroundStyle(.primary)
                                    Text(mode.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if draft.visibility == mode {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
                if draft.visibility == .visibleTo || draft.visibility == .hiddenFrom {
                    let labels = filteredLabels
                    let contacts = store?.directContactsForPicker(query) ?? []
                    Section {
                        if labels.isEmpty {
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? "暂无标签（可点击右上角刷新标签）" : "没有匹配的标签")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            ForEach(labels) { label in
                                let selected = selectedTagBinding.wrappedValue.contains(label.id)
                                let members = store?.contacts(inLabel: label.id) ?? []
                                Button {
                                    toggleTag(label.id)
                                } label: {
                                    HStack {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                                        Text(label.name).foregroundStyle(.primary)
                                        Spacer()
                                        Text("\(members.count) 人")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(draft.visibility == .visibleTo ? "选择可见标签（可多选）" : "选择不可见标签（可多选）")
                    }
                    Section {
                        if contacts.isEmpty {
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? "暂无可选联系人" : "没有匹配的联系人")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            ForEach(contacts) { chat in
                                let selected = selectedUserBinding.wrappedValue.contains(chat.id)
                                Button {
                                    toggleUser(chat.id)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                                        Avatar(chat: chat, size: 32, store: store, workspace: workspace)
                                        Text(store?.currentTitle(chat) ?? chat.title)
                                            .foregroundStyle(.primary).lineLimit(1)
                                        Spacer()
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(draft.visibility == .visibleTo ? "选择可见联系人（可多选）" : "选择不可见联系人（可多选）")
                    } footer: {
                        let tagCount = selectedTagBinding.wrappedValue.count
                        let userCount = selectedUserBinding.wrappedValue.count
                        let expanded = selectedUserBinding.wrappedValue.union(store?.contactIDs(inLabels: selectedTagBinding.wrappedValue) ?? []).count
                        Text("已选 \(tagCount) 个标签、\(userCount) 位联系人（本机已解析共 \(expanded) 位好友）。")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "搜索标签或联系人")
            .navigationTitle("谁可以看")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if draft.visibility == .visibleTo || draft.visibility == .hiddenFrom {
                        Button {
                            Task { await syncLabels() }
                        } label: {
                            if refreshing { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                        .disabled(refreshing)
                        .accessibilityLabel("刷新标签与联系人")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: draft.visibility) {
                guard draft.visibility == .visibleTo || draft.visibility == .hiddenFrom else { return }
                if let store, store.contactLabels().isEmpty || !store.pendingContactLabelPeers().isEmpty {
                    await syncLabels()
                }
            }
        }
    }

    private var filteredLabels: [ContactLabel] {
        let all = store?.contactLabels() ?? []
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.name.localizedStandardContains(trimmed) }
    }

    private func toggleTag(_ id: UInt32) {
        var current = selectedTagBinding.wrappedValue
        if current.contains(id) { current.remove(id) } else { current.insert(id) }
        selectedTagBinding.wrappedValue = current
    }

    private func toggleUser(_ id: String) {
        var current = selectedUserBinding.wrappedValue
        if current.contains(id) { current.remove(id) } else { current.insert(id) }
        selectedUserBinding.wrappedValue = current
    }

    private func syncLabels() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        _ = await workspace.refreshContactLabels()
        if let store {
            await workspace.refreshMissingContactLabels(in: store)
        }
    }
}

@MainActor
private struct MomentMentionPickerSheet: View {
    let workspace: NativeWorkspace
    @Binding var selectedIDs: Set<String>
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var store: DemoStore? { workspace.messageInboxForDisplay }

    var body: some View {
        let contacts = store?.directContactsForPicker(query) ?? []
        NavigationStack {
            List {
                if !selectedIDs.isEmpty {
                    Section {
                        Button("清空已选（\(selectedIDs.count)）", role: .destructive) {
                            selectedIDs = []
                        }
                    }
                }
                Section("选择提醒的联系人（可多选，最多 200 人）") {
                    if contacts.isEmpty {
                        ContentUnavailableView(
                            query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "暂无可选联系人" : "没有匹配的联系人",
                            systemImage: "person.2"
                        )
                    } else {
                        ForEach(contacts) { chat in
                            let selected = selectedIDs.contains(chat.id)
                            Button {
                                if selected { selectedIDs.remove(chat.id) }
                                else if selectedIDs.count < 200 { selectedIDs.insert(chat.id) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    Avatar(chat: chat, size: 32, store: store, workspace: workspace)
                                    Text(store?.currentTitle(chat) ?? chat.title)
                                        .foregroundStyle(.primary).lineLimit(1)
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "搜索联系人")
            .navigationTitle("提醒谁看")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

@MainActor
@Observable
private final class MomentLocationSearchModel: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    @ObservationIgnored private let geocoder = CLGeocoder()
    @ObservationIgnored private var activeSearch: MKLocalSearch?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?

    var authorizationStatus: CLAuthorizationStatus
    var locating = false
    var searching = false
    var statusMessage: String?
    var currentCity = ""
    var currentCountry = ""
    var currentCoordinate: CLLocationCoordinate2D?
    var cityLocation: MomentDraftLocation?
    var nearbyPlaces: [MomentDraftLocation] = []
    var searchResults: [MomentDraftLocation] = []

    override init() {
        authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func onAppear() {
        authorizationStatus = manager.authorizationStatus
        switch authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            requestCurrentLocation()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            statusMessage = "未获得定位权限，可直接在上方搜索地点或自定义位置。"
        @unknown default:
            break
        }
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        activeSearch?.cancel()
        activeSearch = nil
        geocoder.cancelGeocode()
        manager.stopUpdatingLocation()
        locating = false
    }

    func requestCurrentLocation() {
        authorizationStatus = manager.authorizationStatus
        switch authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            locating = true
            statusMessage = nil
            manager.requestLocation()
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            statusMessage = "定位权限已关闭，可在系统设置开启，或直接搜索地点。"
        @unknown default:
            break
        }
    }

    func scheduleSearch(query: String) {
        debounceTask?.cancel()
        activeSearch?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searching = false
            searchResults = []
            return
        }
        searching = true
        debounceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            await self?.runSearch(query: trimmed)
        }
    }

    private func runSearch(query: String) async {
        activeSearch?.cancel()
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let coord = currentCoordinate {
            request.region = MKCoordinateRegion(
                center: coord,
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
        }
        let search = MKLocalSearch(request: request)
        activeSearch = search
        do {
            let response = try await search.start()
            guard !Task.isCancelled else { return }
            let mapped = response.mapItems.enumerated().compactMap { index, item in
                Self.mapLocation(from: item, index: index, fallbackCity: currentCity, fallbackCountry: currentCountry)
            }
            searchResults = mapped
            searching = false
        } catch {
            if !Task.isCancelled {
                searchResults = []
                searching = false
            }
        }
    }

    private func loadNearby(for location: CLLocation) async {
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            if let placemark = placemarks.first {
                let city = Self.pickCity(from: placemark)
                let country = placemark.country ?? ""
                currentCity = city
                currentCountry = country
                let street = [placemark.subLocality, placemark.thoroughfare, placemark.subThoroughfare]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined()
                if !city.isEmpty {
                    cityLocation = MomentDraftLocation(
                        id: "city:\(city)",
                        city: city,
                        poiName: city,
                        poiAddress: street,
                        country: country,
                        latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude,
                        classifyID: "",
                        classifyType: 1
                    )
                }
            }
        } catch {
            // Keep manual/POI lookup working even if reverse geocoder is unavailable.
        }

        let poiRequest = MKLocalPointsOfInterestRequest(center: location.coordinate, radius: 1_500)
        let search = MKLocalSearch(request: poiRequest)
        if let response = try? await search.start(), !Task.isCancelled {
            nearbyPlaces = response.mapItems.prefix(30).enumerated().compactMap { index, item in
                Self.mapLocation(from: item, index: index, fallbackCity: currentCity, fallbackCountry: currentCountry)
            }
        }
        locating = false
    }

    private nonisolated static func pickCity(from placemark: CLPlacemark) -> String {
        for candidate in [placemark.locality, placemark.administrativeArea, placemark.subAdministrativeArea] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return ""
    }

    private static func mapLocation(
        from item: MKMapItem,
        index: Int,
        fallbackCity: String,
        fallbackCountry: String
    ) -> MomentDraftLocation? {
        let placemark = item.placemark
        let city = Self.pickCity(from: placemark).isEmpty ? fallbackCity : Self.pickCity(from: placemark)
        let poiName = (item.name ?? placemark.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !city.isEmpty || !poiName.isEmpty else { return nil }
        let address = [placemark.administrativeArea, placemark.locality, placemark.subLocality, placemark.thoroughfare, placemark.subThoroughfare]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { acc, part in
                if !acc.contains(part) { acc.append(part) }
            }
            .joined()
        let coord = placemark.coordinate
        let country = (placemark.country ?? fallbackCountry).trimmingCharacters(in: .whitespacesAndNewlines)
        return MomentDraftLocation(
            id: "\(index):\(poiName):\(coord.latitude):\(coord.longitude)",
            city: city,
            poiName: poiName.isEmpty ? city : poiName,
            poiAddress: address,
            country: country,
            latitude: coord.latitude,
            longitude: coord.longitude,
            classifyID: "",
            classifyType: 2
        )
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.requestCurrentLocation()
            } else if status == .denied || status == .restricted {
                self.locating = false
                self.statusMessage = "未获得定位权限，可直接在上方搜索地点或自定义位置。"
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentCoordinate = latest.coordinate
            self.statusMessage = nil
            await self.loadNearby(for: latest)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.locating = false
            self.statusMessage = "未能获取当前位置，可在上方搜索地点或输入自定义名称。"
        }
    }
}

@MainActor
private struct MomentLocationPickerSheet: View {
    @Binding var selected: MomentDraftLocation?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var model = MomentLocationSearchModel()

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            List {
                Section {
                    Button {
                        selected = nil
                        dismiss()
                    } label: {
                        HStack {
                            Text("不显示位置").foregroundStyle(.primary)
                            Spacer()
                            if selected == nil {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    if let currentSelected = selected {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(currentSelected.displayLabel).foregroundStyle(.primary)
                                if !currentSelected.poiAddress.isEmpty {
                                    Text(currentSelected.poiAddress).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                }

                if trimmedQuery.isEmpty {
                    Section {
                        if model.locating {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在获取当前位置与附近地点…").font(.subheadline).foregroundStyle(.secondary)
                            }
                        } else {
                            Button {
                                model.requestCurrentLocation()
                            } label: {
                                Label(model.currentCoordinate == nil ? "获取当前位置" : "重新定位并刷新附近地点",
                                      systemImage: "location.fill")
                            }
                        }
                        if let statusMessage = model.statusMessage {
                            Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                        }
                        if let cityLoc = model.cityLocation {
                            locationRow(cityLoc, subtitle: "仅显示所在城市")
                        }
                    } header: {
                        Text("当前定位")
                    }

                    if !model.nearbyPlaces.isEmpty {
                        Section("附近地点") {
                            ForEach(model.nearbyPlaces) { item in
                                locationRow(item, subtitle: item.poiAddress.isEmpty ? item.city : item.poiAddress)
                            }
                        }
                    }
                } else {
                    Section("使用自定义位置") {
                        let custom = MomentDraftLocation(
                            id: "custom:\(trimmedQuery)",
                            city: model.currentCity,
                            poiName: trimmedQuery,
                            poiAddress: "",
                            country: model.currentCountry,
                            latitude: model.currentCoordinate?.latitude ?? 0,
                            longitude: model.currentCoordinate?.longitude ?? 0,
                            classifyID: "",
                            classifyType: 0
                        )
                        Button {
                            selected = custom
                            dismiss()
                        } label: {
                            HStack {
                                Label("使用「\(trimmedQuery)」", systemImage: "mappin.and.ellipse")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if let city = model.currentCity.isEmpty ? nil : model.currentCity {
                                    Text(city).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Section("搜索结果") {
                        if model.searching {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在搜索地点…").font(.subheadline).foregroundStyle(.secondary)
                            }
                        } else if model.searchResults.isEmpty {
                            Text("没有找到匹配地点，可直接使用上方自定义位置。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            ForEach(model.searchResults) { item in
                                locationRow(item, subtitle: item.poiAddress.isEmpty ? item.city : item.poiAddress)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "搜索或输入所在位置")
            .navigationTitle("所在位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { model.onAppear() }
            .onDisappear { model.stop() }
            .onChange(of: query) { _, next in model.scheduleSearch(query: next) }
        }
    }

    @ViewBuilder
    private func locationRow(_ item: MomentDraftLocation, subtitle: String) -> some View {
        Button {
            selected = item
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.poiName).foregroundStyle(.primary)
                    if !subtitle.isEmpty && subtitle != item.poiName {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if selected?.city == item.city && selected?.poiName == item.poiName {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
        }
    }
}

@MainActor
private struct MomentShareCardSheet: View {
    @Binding var card: MomentDraftShareCard?
    @Environment(\.dismiss) private var dismiss

    @State private var kind: MomentDraftShareCardKind = .link
    @State private var title = ""
    @State private var subtitle = ""
    @State private var url = ""
    @State private var secondaryURL = ""
    @State private var tertiaryURL = ""
    @State private var sourceName = ""
    @State private var sourceUsername = ""
    @State private var objectID = ""
    @State private var nonceID = ""
    @State private var liveID = ""
    @State private var mediaID = ""
    @State private var serializedItem = ""
    @State private var appID = ""
    @State private var asInvite = false
    @State private var showOptional = false

    private var candidate: MomentDraftShareCard {
        switch kind {
        case .link:
            .link(title: title, description: subtitle, url: url, thumbURL: secondaryURL, sourceName: sourceName)
        case .article:
            .article(title: title, digest: subtitle, url: url, coverURL: secondaryURL, sourceUsername: sourceUsername, sourceName: sourceName)
        case .channelsVideo:
            .channelsVideo(objectID: objectID, objectNonceID: nonceID, nickname: sourceName, username: sourceUsername, avatar: tertiaryURL, desc: subtitle, coverURL: secondaryURL, mediaURL: url)
        case .channelsLive:
            .channelsLive(liveID: liveID, objectID: objectID, nonceID: nonceID, finderUsername: sourceUsername, nickname: sourceName, headURL: tertiaryURL, desc: subtitle, coverURL: secondaryURL, asInvite: asInvite)
        case .music:
            .music(title: title, singer: sourceName, webURL: url, dataURL: secondaryURL, lowBandURL: tertiaryURL, coverURL: subtitle, appID: appID)
        case .musicShare:
            .musicShare(title: title, singer: sourceName, album: subtitle, webURL: url, dataURL: secondaryURL, coverURL: tertiaryURL, mid: mediaID, mvObjectID: objectID, mvNonceID: nonceID, duration: 0, appID: appID)
        case .tingListen:
            .tingListen(listenID: mediaID, listenItem: serializedItem, itemType: 0, title: title, url: url)
        case .tingCategory:
            .tingCategory(categoryID: mediaID, categoryItem: serializedItem, itemType: 0, title: title, url: url)
        }
    }

    private var looksLikeOfficialArticle: Bool {
        kind == .link && url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains("mp.weixin.qq.com/s")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("卡片类型") {
                    Picker("类型", selection: $kind) {
                        ForEach(MomentDraftShareCardKind.allCases) { item in
                            Label(item.title, systemImage: item.symbolName).tag(item)
                        }
                    }
                    .pickerStyle(.menu)
                }

                switch kind {
                case .link:
                    Section("链接信息") {
                        TextField("标题（必填）", text: $title)
                        urlInputRow("网页链接（https://...）", text: $url)
                        if looksLikeOfficialArticle {
                            Button("识别为公众号文章链接，切换为“公众号文章”") {
                                kind = .article
                            }
                            .font(.footnote)
                        }
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("摘要描述", text: $subtitle)
                            TextField("来源名称", text: $sourceName)
                            TextField("缩略图链接", text: $secondaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .article:
                    Section("文章信息") {
                        TextField("文章标题（必填）", text: $title)
                        urlInputRow("文章链接（https://mp.weixin.qq.com/s/...）", text: $url)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("文章摘要", text: $subtitle)
                            TextField("公众号名称", text: $sourceName)
                            TextField("公众号原始 ID（gh_...）", text: $sourceUsername).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("封面图链接", text: $secondaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .channelsVideo:
                    Section("视频号视频") {
                        TextField("objectId（必填）", text: $objectID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("objectNonceId（必填）", text: $nonceID).autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("作者昵称", text: $sourceName)
                            TextField("作者账号", text: $sourceUsername).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("视频文案", text: $subtitle)
                            TextField("封面链接", text: $secondaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("视频地址", text: $url).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .channelsLive:
                    Section("视频号直播") {
                        TextField("liveId（必填）", text: $liveID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("objectId（必填）", text: $objectID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("nonceId", text: $nonceID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("主播 finderUsername", text: $sourceUsername).autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("主播昵称", text: $sourceName)
                            TextField("直播标题 / 描述", text: $subtitle)
                            TextField("封面链接", text: $secondaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            Toggle("以直播邀请卡片（finderLiveInvite）发送", isOn: $asInvite)
                        }
                    }

                case .music:
                    Section("音乐卡片") {
                        TextField("歌曲名（必填）", text: $title)
                        TextField("歌手", text: $sourceName)
                        urlInputRow("播放页链接（webUrl）", text: $url)
                        urlInputRow("音频流链接（dataUrl）", text: $secondaryURL)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("封面图链接", text: $subtitle).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("低码率音频链接", text: $tertiaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("来源 AppId", text: $appID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .musicShare:
                    Section("音乐分享（MusicShare）") {
                        TextField("歌曲名（必填）", text: $title)
                        TextField("歌手", text: $sourceName)
                        TextField("音乐 ID（mid）", text: $mediaID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        urlInputRow("播放页链接（webUrl）", text: $url)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("专辑名", text: $subtitle)
                            TextField("音频流链接（dataUrl）", text: $secondaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("封面图链接", text: $tertiaryURL).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("MV objectId", text: $objectID).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("MV nonceId", text: $nonceID).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("来源 AppId", text: $appID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .tingListen:
                    Section("听一听音频") {
                        TextField("listenId（必填）", text: $mediaID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("标题（可选）", text: $title)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("listenItem（Base64）", text: $serializedItem).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("网页链接", text: $url).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }

                case .tingCategory:
                    Section("听一听歌单") {
                        TextField("categoryId（必填）", text: $mediaID).autocorrectionDisabled().textInputAutocapitalization(.never)
                        TextField("歌单标题（可选）", text: $title)
                    }
                    Section {
                        DisclosureGroup("更多信息（可选）", isExpanded: $showOptional) {
                            TextField("categoryItem（Base64）", text: $serializedItem).autocorrectionDisabled().textInputAutocapitalization(.never)
                            TextField("网页链接", text: $url).keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                    }
                }

                if let error = candidate.validationError {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(.orange)
                    }
                }

                if card != nil {
                    Section {
                        Button("移除分享卡片", role: .destructive) {
                            card = nil
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("分享卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        card = candidate
                        dismiss()
                    }
                    .disabled(candidate.validationError != nil)
                }
            }
            .onAppear(perform: loadInitial)
        }
    }

    @ViewBuilder
    private func urlInputRow(_ placeholder: String, text: Binding<String>) -> some View {
        HStack {
            TextField(placeholder, text: text)
                .keyboardType(.URL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("粘贴") {
                if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
                    text.wrappedValue = pasted
                }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
    }

    private func loadInitial() {
        guard let existing = card else { return }
        kind = existing.kind
        switch existing {
        case .link(let t, let d, let u, let thumb, let s):
            title = t; subtitle = d; url = u; secondaryURL = thumb; sourceName = s
        case .article(let t, let d, let u, let cover, let su, let sn):
            title = t; subtitle = d; url = u; secondaryURL = cover; sourceUsername = su; sourceName = sn
        case .channelsVideo(let oid, let nonce, let nick, let user, let av, let d, let cover, let media):
            objectID = oid; nonceID = nonce; sourceName = nick; sourceUsername = user; tertiaryURL = av; subtitle = d; secondaryURL = cover; url = media
        case .channelsLive(let lid, let oid, let nonce, let fu, let nick, let head, let d, let cover, let inv):
            liveID = lid; objectID = oid; nonceID = nonce; sourceUsername = fu; sourceName = nick; tertiaryURL = head; subtitle = d; secondaryURL = cover; asInvite = inv
        case .music(let t, let s, let w, let d, let l, let c, let a):
            title = t; sourceName = s; url = w; secondaryURL = d; tertiaryURL = l; subtitle = c; appID = a
        case .musicShare(let t, let s, let al, let w, let d, let c, let mid, let mvOid, let mvNonce, _, let a):
            title = t; sourceName = s; subtitle = al; url = w; secondaryURL = d; tertiaryURL = c; mediaID = mid; objectID = mvOid; nonceID = mvNonce; appID = a
        case .tingListen(let lid, let item, _, let t, let u):
            mediaID = lid; serializedItem = item; title = t; url = u
        case .tingCategory(let cid, let item, _, let t, let u):
            mediaID = cid; serializedItem = item; title = t; url = u
        }
    }
}
