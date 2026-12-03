import AVKit
import CoreTransferable
import CryptoKit
import Darwin
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The native note editor keeps an ordered draft distinct from the cloud item.
@MainActor
struct FavoriteNoteDraftsPanel: View {
    let store: NoteDraftStore
    let displayed: () -> Bool
    let uploadProfileGeneration: () -> UInt64?
    let checkUploadProfile: (UInt64) async throws -> CloudFavoriteUploadProfile
    let connectedAccountName: () -> String
    let locationChoices: () -> [CloudFavorite]
    let reviewLocation: (CloudFavoriteLocationReference, UInt64) async throws -> CloudFavoriteLocationCopy
    let canSubmitTextNote: () -> Bool
    let noteStatus: (UUID) -> CloudFavoritesCache.NoteStatus
    let submitTextNote: (CloudFavoriteTextNote, UInt64) async throws -> CloudFavoriteReceipt
    let submitMixedNote: (CloudFavoriteMixedNote, UInt64, FileTransferSignal) async throws -> CloudFavoriteReceipt

    @Environment(\.scenePhase) private var scene
    @State private var drafts: [NoteDraft] = []
    @State private var editor: Editor?
    @State private var deleting: NoteDraft?
    @State private var failed = false
    @State private var profileTask: Task<Void, Never>?
    @State private var profileCheck: UUID?
    @State private var profileResult: CloudFavoriteUploadProfile?
    @State private var profileCheckedGeneration: UInt64?
    @State private var profileFailed = false

    private struct Editor: Identifiable {
        let id = UUID()
        let draft: NoteDraft?
    }

    private var active: Bool { scene == .active && displayed() }
    private func uploadRouteAdmitted(requiresMixedRoute: Bool, hasVideo: Bool) -> Bool {
        guard active, let profileResult, let profileCheckedGeneration,
              profileCheckedGeneration == uploadProfileGeneration() else { return false }
        if requiresMixedRoute {
            return profileResult.mixedNoteUploadReady == true &&
                (!hasVideo || profileResult.mixedNoteVideoUploadReady == true)
        }
        return profileResult.textNoteUploadReady == true
    }

    var body: some View {
        Group {
            if active {
                List {
                    Section {
                        if failed {
                            ContentUnavailableView("无法读取本机草稿", systemImage: "exclamationmark.circle")
                            Button("重新读取") { refresh() }
                        } else if drafts.isEmpty {
                            ContentUnavailableView("还没有笔记草稿", systemImage: "note.text")
                        }
                        ForEach(drafts, id: \.id) { draft in
                            Button {
                                guard active else { return }
                                editor = Editor(draft: draft)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: displayTitle(draft)).foregroundStyle(.primary).lineLimit(1)
                                    HStack {
                                        Text("\(draft.blocks.count) 个内容块")
                                        Text(draft.updated, style: .date)
                                    }
                                    .font(.footnote).foregroundStyle(.secondary)
                                    switch noteStatus(draft.id) {
                                    case .confirmed:
                                        Text("已上传到微信").font(.footnote).foregroundStyle(.secondary)
                                    case .pending, .unresolved:
                                        Text("上传结果未确认").font(.footnote).foregroundStyle(.secondary)
                                    case .available:
                                        EmptyView()
                                    }
                                }
                            }
                            .swipeActions {
                                Button("删除", role: .destructive) { if active { deleting = draft } }
                            }
                        }
                    } footer: {
                        Text("草稿保存在这台 iPhone。只有明确确认后，才会尝试将受支持的草稿上传为微信笔记。")
                    }
                    uploadProfileSection
                }
                .refreshable { refresh() }
            } else {
                ContentUnavailableView("笔记草稿暂不可用", systemImage: "lock")
            }
        }
        .navigationTitle("笔记草稿")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if active { editor = Editor(draft: nil) }
                } label: { Image(systemName: "plus") }
                .accessibilityLabel("新建笔记草稿")
                .disabled(!active || failed)
            }
        }
        .task(id: active) {
            if active { refresh() }
            else { drafts = []; deleting = nil; resetProfileCheck() }
        }
        .onChange(of: uploadProfileGeneration()) { _, _ in resetProfileCheck() }
        .onDisappear { resetProfileCheck() }
        .sheet(item: $editor, onDismiss: refresh) { selection in
            FavoriteNoteDraftEditor(
                store: store, displayed: displayed, original: selection.draft,
                connectionGeneration: uploadProfileGeneration, accountName: connectedAccountName,
                locationChoices: locationChoices, reviewLocation: reviewLocation,
                uploadRouteAdmitted: { requiresMixedRoute, hasVideo in uploadRouteAdmitted(requiresMixedRoute: requiresMixedRoute, hasVideo: hasVideo) },
                canSubmitTextNote: canSubmitTextNote, noteStatus: noteStatus,
                submitTextNote: submitTextNote, submitMixedNote: submitMixedNote
            )
        }
        .confirmationDialog("删除这条本机笔记草稿？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { draft in
            Button("删除草稿", role: .destructive) {
                guard active else { return }
                do { try store.delete(draft); refresh() }
                catch { refresh(); failed = true }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只会删除本机草稿和草稿附件，不会修改微信收藏。")
        }
        .privacySensitive()
    }

    private var uploadProfileSection: some View {
        Section {
            Button(action: startProfileCheck) {
                if profileTask == nil {
                    Label("检查微信上传配置", systemImage: "network")
                } else {
                    ProgressView("正在读取配置…")
                }
            }
            .disabled(!active || uploadProfileGeneration() == nil || profileTask != nil)
            if let profile = profileResult {
                LabeledContent("普通候选配置", value: profile.normalCandidate ? "已观测到" : "未观测到")
                LabeledContent("安全候选配置", value: profile.safeCandidate ? "已观测到" : "未观测到")
                LabeledContent("附加配置", value: profile.additionalConfiguration ? "已观测到" : "未观测到")
                if profile.textNoteUploadReady == true {
                    Text("当前配置允许尝试上传纯文字笔记。").foregroundStyle(.secondary)
                }
                if profile.mixedNoteUploadReady == true {
                    Text(profile.mixedNoteVideoUploadReady == true ?
                         "当前配置允许尝试上传含待办、分隔线或附件的笔记。" : "当前配置允许尝试上传含待办、分隔线、图片或 PDF 的笔记，不含视频。")
                        .foregroundStyle(.secondary)
                } else if profile.textNoteUploadReady != true {
                    Text(profile.hasCandidate ? "观测到候选配置，但当前不能尝试上传笔记。" : "未确认可用的候选配置。")
                        .foregroundStyle(.secondary)
                }
            } else if profileFailed {
                Label("未能读取配置，请确认微信连接后再试。", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            } else if uploadProfileGeneration() == nil {
                Text("连接微信后可检查。").foregroundStyle(.secondary)
            }
        } header: {
            Text("上传配置检查")
        } footer: {
            Text("只读取当前连接返回的配置，不读取或上传草稿内容，也不创建收藏。看到候选配置不代表已经验证上传。")
        }
    }

    private func startProfileCheck() {
        guard active, let generation = uploadProfileGeneration(), profileTask == nil else { return }
        let id = UUID()
        profileCheck = id
        profileResult = nil
        profileCheckedGeneration = nil
        profileFailed = false
        profileTask = Task { @MainActor in
            defer {
                if profileCheck == id {
                    profileCheck = nil
                    profileTask = nil
                }
            }
            do {
                let result = try await checkUploadProfile(generation)
                guard !Task.isCancelled, profileCheck == id, active, uploadProfileGeneration() == generation else { return }
                profileCheckedGeneration = generation
                profileResult = result
            } catch {
                guard !Task.isCancelled, profileCheck == id, active, uploadProfileGeneration() == generation else { return }
                profileFailed = true
            }
        }
    }

    private func resetProfileCheck() {
        profileTask?.cancel()
        profileTask = nil
        profileCheck = nil
        profileResult = nil
        profileCheckedGeneration = nil
        profileFailed = false
    }

    private func displayTitle(_ draft: NoteDraft) -> String {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        return draft.blocks.lazy.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "未命名笔记"
    }

    private func refresh() {
        guard active else { return }
        do { drafts = try store.list(); failed = false }
        catch { drafts = []; failed = true }
    }
}

@MainActor
private struct FavoriteNoteDraftEditor: View {
    let store: NoteDraftStore
    let displayed: () -> Bool
    let connectionGeneration: () -> UInt64?
    let accountName: () -> String
    let locationChoices: () -> [CloudFavorite]
    let reviewLocation: (CloudFavoriteLocationReference, UInt64) async throws -> CloudFavoriteLocationCopy
    let uploadRouteAdmitted: (Bool, Bool) -> Bool
    let canSubmitTextNote: () -> Bool
    let noteStatus: (UUID) -> CloudFavoritesCache.NoteStatus
    let submitTextNote: (CloudFavoriteTextNote, UInt64) async throws -> CloudFavoriteReceipt
    let submitMixedNote: (CloudFavoriteMixedNote, UInt64, FileTransferSignal) async throws -> CloudFavoriteReceipt

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var checkpoint: NoteDraft?
    @State private var title: String
    @State private var blocks: [NoteDraft.Block]
    @State private var importing: Task<Void, Never>?
    @State private var photo: PhotosPickerItem?
    @State private var movie: PhotosPickerItem?
    @State private var files = false
    @State private var confirmClose = false
    @State private var issue: LocalizedStringKey?
    @State private var preview: Preview?
    @State private var mediaURLs: [UUID: URL] = [:]
    @State private var todoEditor: TodoEditor?
    @State private var linkEditor: LinkEditor?
    @State private var choosingLocation = false
    @State private var uploadReview: UploadReview?
    @State private var uploadTask: Task<Void, Never>?
    @State private var uploadAttempt: UUID?
    @State private var uploadSignal: FileTransferSignal?
    @State private var uploadPreparing = false
    @State private var uploadPreparationFailed = false
    @State private var locationReviewFailed = false
    @State private var preparedMixedNote: CloudFavoriteMixedNote?
    @State private var uploadReceipt: CloudFavoriteReceipt?
    @FocusState private var focused: UUID?

    private struct Preview: Identifiable {
        let id: UUID
        let url: URL
        let isVideo: Bool
    }

    private struct LinkEditor: Identifiable {
        let id = UUID()
        let blockID: UUID?
        let text: String
        let address: String
    }

    private struct TodoEditor: Identifiable {
        let id = UUID()
        let blockID: UUID?
        let text: String
        let checked: Bool
    }

    private struct UploadReview: Identifiable {
        let id = UUID()
        let draft: NoteDraft
        let snapshot: NoteDraftStore.CloudUploadSnapshot
        let textNote: CloudFavoriteTextNote?
        let generation: UInt64
        let accountName: String

        var isMixed: Bool { textNote == nil }
        var references: [CloudFavoriteLocationReference] {
            var seen = Set<CloudFavoriteLocationReference>()
            return snapshot.blocks.compactMap { block in
                guard case .location(_, let reference) = block, seen.insert(reference).inserted else { return nil }
                return reference
            }
        }
        var hasVideo: Bool {
            snapshot.blocks.contains {
                if case .media(let asset) = $0 { return asset.kind == .video }
                return false
            }
        }
    }

    init(store: NoteDraftStore, displayed: @escaping () -> Bool, original: NoteDraft?,
         connectionGeneration: @escaping () -> UInt64?, accountName: @escaping () -> String,
         locationChoices: @escaping () -> [CloudFavorite],
         reviewLocation: @escaping (CloudFavoriteLocationReference, UInt64) async throws -> CloudFavoriteLocationCopy,
         uploadRouteAdmitted: @escaping (Bool, Bool) -> Bool, canSubmitTextNote: @escaping () -> Bool,
         noteStatus: @escaping (UUID) -> CloudFavoritesCache.NoteStatus,
         submitTextNote: @escaping (CloudFavoriteTextNote, UInt64) async throws -> CloudFavoriteReceipt,
         submitMixedNote: @escaping (CloudFavoriteMixedNote, UInt64, FileTransferSignal) async throws -> CloudFavoriteReceipt) {
        self.store = store
        self.displayed = displayed
        self.connectionGeneration = connectionGeneration
        self.accountName = accountName
        self.locationChoices = locationChoices
        self.reviewLocation = reviewLocation
        self.uploadRouteAdmitted = uploadRouteAdmitted
        self.canSubmitTextNote = canSubmitTextNote
        self.noteStatus = noteStatus
        self.submitTextNote = submitTextNote
        self.submitMixedNote = submitMixedNote
        _checkpoint = State(initialValue: original)
        _title = State(initialValue: original?.title ?? "")
        _blocks = State(initialValue: original?.blocks ?? [])
    }

    private var active: Bool { scene == .active && displayed() }
    private var editable: Bool { active && importing == nil && uploadTask == nil && uploadReview == nil }
    private var uploadStatus: CloudFavoritesCache.NoteStatus { checkpoint.map { noteStatus($0.id) } ?? .available }
    private var requiresMixedRoute: Bool { blocks.contains { $0.kind != .text } }
    private var hasVideo: Bool { blocks.contains { $0.kind == .video } }
    private var canReviewContent: Bool { requiresMixedRoute || hasText }
    private var hasText: Bool {
        blocks.contains { $0.kind == .text && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var hasRoom: Bool { blocks.count < NoteDraftStore.maxBlocks }
    private var hasRoomForLocation: Bool {
        hasRoom && blocks.lazy.filter { [.photo, .video, .pdf, .location].contains($0.kind) }
            .count < CloudFavoriteMixedNote.maxAssets
    }
    private var dirty: Bool { title != (checkpoint?.title ?? "") || blocks != (checkpoint?.blocks ?? []) }
    private var hasContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || blocks.contains {
            $0.kind != .text || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if active {
                    Form {
                        Section {
                            TextField("标题（可选）", text: $title)
                                .onChange(of: title) { _, value in
                                    title = Self.limit(value, bytes: NoteDraftStore.maxTitleBytes)
                                }
                            .disabled(!editable)
                        } footer: {
                            Label("本机草稿 · 修改不会自动同步", systemImage: "iphone").foregroundStyle(.secondary)
                        }
                        ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                            blockRow(index, block: block)
                        }
                        addSection
                        uploadSection
                    }
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    ContentUnavailableView("笔记草稿暂不可用", systemImage: "lock")
                }
            }
            .navigationTitle(checkpoint == nil ? "新建笔记草稿" : "编辑笔记草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        guard importing == nil, uploadTask == nil else { return }
                        if active && dirty { confirmClose = true } else { dismiss() }
                    }
                    .disabled(importing != nil || uploadTask != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存草稿") {
                        guard editable && hasContent else { return }
                        do { _ = try recordEdits(); dismiss() }
                        catch { issue = "本机草稿未能保存。请返回列表后重试。" }
                    }
                    .disabled(!editable || !hasContent || (!dirty && checkpoint != nil))
                }
            }
        }
        .interactiveDismissDisabled(dirty || importing != nil || uploadTask != nil)
        .onChange(of: active, initial: true) { _, allowed in
            if allowed { refreshMediaURLs() }
            else {
                importing?.cancel(); preview = nil; todoEditor = nil; linkEditor = nil; choosingLocation = false
                mediaURLs = [:]; invalidateUploadReview()
            }
        }
        .onChange(of: connectionGeneration()) { _, _ in invalidateUploadReview() }
        .onDisappear { importing?.cancel(); invalidateUploadReview() }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            takePicker(item, as: .photo)
        }
        .onChange(of: movie) { _, item in
            guard let item else { return }
            movie = nil
            takePicker(item, as: .video)
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.image, .movie, .pdf]) { outcome in
            guard editable else { return }
            guard case .success(let url) = outcome, let type = UTType(filenameExtension: url.pathExtension) else {
                issue = "无法读取所选文件。"
                return
            }
            let kind: NoteDraft.MediaKind
            if type.conforms(to: .image) { kind = .photo }
            else if type.conforms(to: .movie) { kind = .video }
            else if type.conforms(to: .pdf) { kind = .pdf }
            else { issue = "所选文件不是支持的图片、视频或 PDF。"; return }
            addMedia(kind) { (url, nil) }
        }
        .sheet(item: $todoEditor) { editor in
            if active {
                FavoriteNoteTodoEditor(text: editor.text, checked: editor.checked,
                    maximum: authorBudget(excluding: editor.blockID), existing: editor.blockID != nil) { text, checked in
                        saveTodo(editor, text: text, checked: checked)
                    }
            }
        }
        .sheet(item: $linkEditor) { editor in
            if active {
                FavoriteNoteDraftLinkEditor(text: editor.text, address: editor.address, editing: editor.blockID != nil,
                                            maximum: authorBudget(excluding: editor.blockID)) { text, address in
                    saveLink(editor, text: text, address: address)
                }
            }
        }
        .sheet(isPresented: $choosingLocation) {
            if active {
                FavoriteNoteDraftLocationPicker(accountName: accountName(), favorites: locationChoices()) { reference in
                    addLocation(reference)
                }
            }
        }
        .sheet(item: $uploadReview, onDismiss: {
            uploadReceipt = nil; uploadPreparationFailed = false; locationReviewFailed = false
            uploadPreparing = false; preparedMixedNote = nil
        }) { review in
            if active, connectionGeneration() == review.generation {
                uploadConfirmation(review)
            }
        }
        .sheet(item: $preview) { target in
            if active {
                FavoriteNoteMediaPreview(url: target.url, isVideo: target.isVideo)
            }
        }
        .confirmationDialog("放弃未保存的修改？", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("已导入的附件仍保留在本机草稿中。")
        }
        .alert("笔记草稿", isPresented: Binding(
            get: { issue != nil }, set: { if !$0 { issue = nil } })
        ) {
            Button("好", role: .cancel) { issue = nil }
        } message: {
            if let issue { Text(issue) }
        }
        .privacySensitive()
    }

    private var addSection: some View {
        Section {
            Group {
                Button {
                    guard editable && hasRoom else { return }
                    let block = NoteDraft.Block(text: "")
                    blocks.append(block)
                    focused = block.id
                } label: {
                    Label("添加文字", systemImage: "text.alignleft")
                }
                Button {
                    guard editable, hasRoom else { return }
                    focused = nil
                    todoEditor = .init(blockID: nil, text: "", checked: false)
                } label: {
                    Label("添加待办事项", systemImage: "checkmark.square")
                }
                Button {
                    guard editable, hasRoom else { return }
                    focused = nil
                    blocks.append(.divider())
                } label: {
                    Label("添加分隔线", systemImage: "minus")
                }
                Button {
                    guard editable, hasRoom else { return }
                    focused = nil
                    linkEditor = .init(blockID: nil, text: "", address: "")
                } label: {
                    Label("添加网页链接", systemImage: "link")
                }
                Button {
                    guard editable, hasRoomForLocation else { return }
                    focused = nil
                    choosingLocation = true
                } label: {
                    Label("从微信收藏添加位置", systemImage: "location")
                }
                .disabled(!hasRoomForLocation)
                PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                    Label("从相册添加图片", systemImage: "photo")
                }
                PhotosPicker(selection: $movie, matching: .videos, preferredItemEncoding: .current) {
                    Label("从相册添加视频", systemImage: "video")
                }
                Button { if editable && hasRoom { files = true } } label: {
                    Label("从文件添加", systemImage: "folder")
                }
            }
            .disabled(!editable || !hasRoom)
            if importing != nil {
                ProgressView("正在导入到本机草稿…")
                Button("取消导入", role: .cancel) { importing?.cancel() }
            }
        } footer: {
            if hasRoom { Text("可混排文字、待办、分隔线、网页链接、收藏位置和附件。位置只从已同步的微信收藏选择，不使用设备定位。") }
            else { Text("已达到草稿的内容块上限。") }
        }
    }

    private var uploadSection: some View {
        Section {
            switch uploadStatus {
            case .confirmed:
                Label("已上传到微信", systemImage: "checkmark.circle")
            case .pending, .unresolved:
                Label("上传结果未确认，不会重传这条草稿", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.secondary)
            case .available:
                if !uploadRouteAdmitted(requiresMixedRoute, hasVideo) {
                    Label("请先检查微信是否允许上传此类笔记", systemImage: "network")
                        .foregroundStyle(.secondary)
                } else {
                    Button(requiresMixedRoute ? "预览并上传笔记" : "预览并上传纯文字笔记", action: prepareUploadReview)
                        .disabled(!editable || !canReviewContent ||
                                  !canSubmitTextNote() || connectionGeneration() == nil)
                }
            }
        } header: {
            Text("微信云端笔记")
        } footer: {
            Text("可只添加待办、分隔线、网页链接、收藏位置或附件，标题不必填写。上传后仍保留本机草稿，后续修改不会自动同步。")
        }
    }

    private func prepareUploadReview() {
        guard editable, canReviewContent, uploadStatus == .available, canSubmitTextNote(),
              let generation = connectionGeneration(), uploadRouteAdmitted(requiresMixedRoute, hasVideo) else { return }
        focused = nil
        do {
            let draft = try recordEdits()
            let snapshot = try store.cloudUploadSnapshot(draft)
            let paragraphs = snapshot.blocks.compactMap { block -> String? in
                if case .text(_, let value) = block { return value }
                return nil
            }
            let textNote: CloudFavoriteTextNote?
            if paragraphs.count == snapshot.blocks.count {
                guard let note = CloudFavoriteTextNote(account: snapshot.account, draftID: snapshot.draftID,
                        revision: snapshot.revision, title: snapshot.title, paragraphs: paragraphs) else {
                    issue = "这条笔记的文字格式或大小不受支持。文字本身不得超过 8 KB，且编码后须能在一次上传中容纳。"
                    return
                }
                textNote = note
            } else {
                try MixedNoteUploadStaging.checkSnapshot(snapshot)
                textNote = nil
            }
            uploadReceipt = nil
            uploadPreparationFailed = false
            locationReviewFailed = false
            uploadPreparing = false
            preparedMixedNote = nil
            uploadReview = .init(draft: draft, snapshot: snapshot, textNote: textNote, generation: generation,
                                 accountName: accountName())
        } catch is MixedNoteUploadStaging.Issue {
            issue = "无法核对位置、附件或文字。位置和附件合计最多 16 项；支持 JPEG、PNG、MP4 和 PDF，HEIC、HEIF、MOV、M4V 需生成兼容副本。文字合计不超过 8 KiB。"
        } catch { issue = "无法核对这版草稿，请检查附件并保存后再试。" }
    }

    private func uploadConfirmation(_ review: UploadReview) -> some View {
        NavigationStack {
            Form {
                LabeledContent("目标微信账号", value: review.accountName)
                Section("将上传的笔记") {
                    if !review.snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(verbatim: review.snapshot.title).font(.headline)
                    } else {
                        Text("未命名笔记").foregroundStyle(.secondary)
                    }
                    ForEach(Array(review.snapshot.blocks.enumerated()), id: \.offset) { index, block in
                        switch block {
                        case .text(_, let paragraph):
                            if review.isMixed {
                                Text("第 \(index + 1) 项 · 文字").font(.subheadline)
                            }
                            if paragraph.isEmpty && review.isMixed {
                                Text("（空段落）").foregroundStyle(.secondary)
                            } else {
                                Text(verbatim: paragraph.isEmpty ? " " : paragraph).textSelection(.enabled)
                            }
                        case .todo(_, let text, let checked):
                            FavoriteNoteReadOnlyTodo(text: text, checked: checked)
                        case .divider:
                            Divider().accessibilityLabel("分隔线")
                        case .link(_, let text, let address):
                            FavoriteNoteDraftLinkRow(text: text, address: address)
                        case .location(_, let reference):
                            if let note = preparedMixedNote, note.blocks.indices.contains(index),
                               case .location(let copy) = note.blocks[index], copy.reference == reference {
                                CloudFavoriteNoteLocationRow(location: copy.location)
                            } else {
                                Label("第 \(index + 1) 项 · 收藏位置尚未核对", systemImage: "location")
                                    .foregroundStyle(.secondary)
                            }
                        case .media(let asset):
                            VStack(alignment: .leading) {
                                switch asset.kind {
                                case .photo: Label("第 \(index + 1) 项 · 图片", systemImage: "photo")
                                case .video: Label("第 \(index + 1) 项 · 视频", systemImage: "play.rectangle")
                                case .pdf: Label("第 \(index + 1) 项 · PDF", systemImage: "doc")
                                }
                                if asset.kind == .pdf, let name = asset.originalName {
                                    Text(verbatim: name).textSelection(.enabled)
                                }
                                uploadAssetDetails(asset, index: index)
                                if let preview = mixedPreview(at: index) {
                                    Image(uiImage: preview).resizable().scaledToFit()
                                        .frame(maxWidth: .infinity, maxHeight: 160, alignment: .leading)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                    }
                }
                if uploadTask != nil {
                    ProgressView("正在提交微信笔记…")
                } else if uploadPreparing {
                    ProgressView("正在核对附件并准备兼容副本，尚未上传…")
                } else if uploadPreparationFailed {
                    Label(locationReviewFailed ?
                          "未能核对所选位置的原版本，未提交。请同步微信收藏，再移除该位置并重新选择。" :
                          "未能核对附件或生成兼容副本。转换视频须不超过两分钟。未提交任何内容，原件仍保存在本机草稿中。",
                          systemImage: "exclamationmark.circle")
                } else if let uploadReceipt {
                    Text(uploadMessage(uploadReceipt))
                }
            }
            .navigationTitle(review.isMixed ? "确认上传笔记" : "确认上传纯文字笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(uploadReceipt == nil && !uploadPreparationFailed ? "取消" : "关闭") { uploadReview = nil }
                        .disabled(uploadTask != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认上传") { submitUpload(review) }
                        .disabled(uploadTask != nil || uploadReceipt != nil || uploadPreparationFailed ||
                                  (review.isMixed && preparedMixedNote == nil) ||
                                  !canSubmitTextNote() || !uploadRouteAdmitted(review.isMixed, review.hasVideo))
                }
            }
        }
        .task(id: review.id) { if review.isMixed { await prepareMixedUpload(review) } }
        .privacySensitive()
        .interactiveDismissDisabled(uploadTask != nil)
    }

    @ViewBuilder private func uploadAssetDetails(_ asset: NoteDraftStore.CloudUploadSnapshot.Attachment,
                                                 index: Int) -> some View {
        let format = CloudFavoriteNoteUploadAssetFormat(extension: asset.fileExtension,
            kind: asset.kind == .photo ? .image : asset.kind == .video ? .video : .file)
        if let format, format.requiresCompatibilityCopy {
            let suffix = format.wireFormat == .jpg ? "JPEG" : "MP4"
            if let note = preparedMixedNote, note.blocks.indices.contains(index),
               case .asset(let actualFormat, let i, _) = note.blocks[index], actualFormat == format.wireFormat,
               note.media.indices.contains(i) {
                let size = ByteCountFormatter.string(fromByteCount: Int64(note.media[i].count), countStyle: .file)
                Label("将上传 \(suffix) 兼容副本 · \(size)，本机原件保留", systemImage: "doc.on.doc")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("将生成 \(suffix) 兼容副本；不会改动本机原件。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            let size = ByteCountFormatter.string(fromByteCount: Int64(asset.byteCount), countStyle: .file)
            Text(verbatim: "\(asset.fileExtension.uppercased()) · \(size)")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func mixedPreview(at index: Int) -> UIImage? {
        guard let note = preparedMixedNote, note.blocks.indices.contains(index),
              case .asset(_, _, let thumbnail) = note.blocks[index], note.media.indices.contains(thumbnail)
        else { return nil }
        return UIImage(data: note.media[thumbnail])
    }

    private func prepareMixedUpload(_ review: UploadReview) async {
        guard active, !Task.isCancelled, !uploadPreparing, preparedMixedNote == nil, !uploadPreparationFailed,
              uploadReview?.id == review.id, connectionGeneration() == review.generation else { return }
        uploadPreparing = true
        defer { if uploadReview?.id == review.id { uploadPreparing = false } }
        let current = {
            !Task.isCancelled && active && uploadReview?.id == review.id &&
                connectionGeneration() == review.generation && uploadRouteAdmitted(true, review.hasVideo)
        }
        do {
            guard current(), (try? store.cloudUploadSnapshot(review.draft)) == review.snapshot else {
                throw MixedNoteUploadStaging.Issue.invalid
            }
            var locationCopies: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy] = [:]
            for reference in review.references {
                guard current() else { return }
                do {
                    let copy = try await reviewLocation(reference, review.generation)
                    guard current() else { return }
                    guard copy.account == review.snapshot.account, copy.reference == reference
                    else { throw MixedNoteUploadStaging.Issue.invalid }
                    locationCopies[reference] = copy
                } catch {
                    if current() { locationReviewFailed = true }
                    throw error
                }
            }
            let mixed = try await MixedNoteUploadStaging.prepare(review.snapshot, locationCopies: locationCopies)
            guard current() else { return }
            guard (try? store.cloudUploadSnapshot(review.draft)) == review.snapshot else {
                throw MixedNoteUploadStaging.Issue.invalid
            }
            preparedMixedNote = mixed
        } catch {
            if current() { uploadPreparationFailed = true }
        }
    }

    private func uploadMessage(_ receipt: CloudFavoriteReceipt) -> LocalizedStringKey {
        if let issue = receipt.noteSaveIssue {
            let pending = receipt.outcome == .needsReview
            switch issue {
            case .invalidNote:
                return "未提交：这条笔记的格式或大小不符合上传条件。请检查草稿。"
            case .locationNotVerified:
                return pending
                    ? "未能复核收藏位置，未提交收藏登记。部分数据可能已上传；请在官方微信核对，不要重传。"
                    : "未提交：未能核对选中的收藏位置。请先同步微信收藏，再重新选择位置。"
            case .uploadRouteUnavailable:
                return "未提交：当前连接没有可用的笔记上传配置。请重新连接，并检查微信上传配置。"
            case .videoRouteUnavailable:
                return "未提交：当前连接不允许上传含视频的笔记。请检查微信上传配置。"
            case .mediaUploadFailed:
                return pending
                    ? "未能确认附件上传，部分数据可能已发送。请在官方微信核对，不要重传。"
                    : "未提交：无法开始上传附件。请检查连接和附件。"
            case .bodyUploadFailed:
                return pending
                    ? "未能确认正文上传，部分数据可能已发送。请在官方微信核对，不要重传。"
                    : "未提交：无法开始上传笔记正文。请检查连接和上传配置。"
            case .registrationNotSent:
                return "笔记数据已上传，但未提交收藏登记。请在官方微信核对，不要重传。"
            case .registrationRefused:
                return "微信拒绝了收藏登记。笔记数据已上传，请在官方微信核对，不要重传。"
            case .registrationResourcesRefused:
                return "微信拒绝了笔记正文或附件的登记。数据已上传，请在官方微信核对，不要重传。"
            case .registrationUnconfirmed:
                return "未收到可核实的收藏登记结果。请在官方微信核对，不要重传。"
            case .readbackUnconfirmed:
                return "微信已返回收藏编号，但尚未核实内容。可到「微信收藏」按编号查询，不要重传。"
            }
        }
        return switch receipt.outcome {
        case .accepted: "微信已确认这条笔记。"
        case .rejected: "微信拒绝了这次上传。草稿仍保存在这台 iPhone。"
        case .notSubmitted: "未提交微信笔记。请检查连接或上传配置后重新确认；本机草稿仍在。"
        case .needsReview: "上传结果未确认。请到官方微信核对，不要重新提交。"
        }
    }

    private func submitUpload(_ review: UploadReview) {
        guard active, uploadTask == nil, uploadReceipt == nil, !uploadPreparationFailed, uploadReview?.id == review.id,
              !review.isMixed || preparedMixedNote?.revision == review.draft.revision,
              uploadStatus == .available, checkpoint?.revision == review.draft.revision,
              !dirty, canSubmitTextNote(), uploadRouteAdmitted(review.isMixed, review.hasVideo),
              connectionGeneration() == review.generation else { return }
        guard (try? store.cloudUploadSnapshot(review.draft)) == review.snapshot else {
            uploadReceipt = .init(outcome: .notSubmitted, id: nil)
            return
        }
        let token = UUID()
        uploadAttempt = token
        uploadTask = Task { @MainActor in
            defer {
                if uploadAttempt == token { uploadSignal = nil; uploadTask = nil; uploadAttempt = nil }
            }
            let current = {
                !Task.isCancelled && active && uploadAttempt == token && uploadReview?.id == review.id &&
                    connectionGeneration() == review.generation
            }
            let canSend = { current() && canSubmitTextNote() && uploadRouteAdmitted(review.isMixed, review.hasVideo) }
            guard canSend() else { return }
            guard (try? store.cloudUploadSnapshot(review.draft)) == review.snapshot else {
                uploadReceipt = .init(outcome: .notSubmitted, id: nil)
                return
            }
            let result: CloudFavoriteReceipt
            if let note = review.textNote {
                do { result = try await submitTextNote(note, review.generation) }
                catch { result = .init(outcome: .notSubmitted, id: nil) }
            } else {
                guard let mixed = preparedMixedNote, mixed.account == review.snapshot.account,
                      mixed.draftID == review.draft.id, mixed.revision == review.draft.revision,
                      let signal = try? FileTransferSignal() else {
                    uploadReceipt = .init(outcome: .notSubmitted, id: nil)
                    return
                }
                uploadSignal = signal
                do { result = try await submitMixedNote(mixed, review.generation, signal) }
                catch { result = .init(outcome: .notSubmitted, id: nil) }
            }
            guard current() else { return }
            uploadReceipt = result
        }
    }

    private func invalidateUploadReview() {
        uploadSignal?.cancel()
        uploadTask?.cancel()
        uploadSignal = nil
        uploadTask = nil
        uploadAttempt = nil
        uploadReview = nil
        preparedMixedNote = nil
        uploadPreparing = false
        uploadPreparationFailed = false
        locationReviewFailed = false
        uploadReceipt = nil
    }

    @ViewBuilder private func blockRow(_ index: Int, block: NoteDraft.Block) -> some View {
        Section {
            if block.kind == .text {
                TextEditor(text: Binding(get: {
                    blocks.first { $0.id == block.id }?.text ?? ""
                }, set: { text in
                    guard editable, let current = blocks.firstIndex(where: { $0.id == block.id }) else { return }
                    blocks[current].text = Self.limit(text, bytes: NoteDraftStore.maxTextBytes)
                }))
                .frame(minHeight: 96)
                .focused($focused, equals: block.id)
                .accessibilityLabel("第 \(index + 1) 段文字")
            } else if block.kind == .todo {
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        guard editable, let slot = blocks.firstIndex(where: { $0.id == block.id }),
                              blocks[slot].kind == .todo, let checked = blocks[slot].checked else { return }
                        blocks[slot].checked = !checked
                    } label: {
                        Image(systemName: block.checked == true ? "checkmark.square.fill" : "square")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(block.checked == true ? "设为未完成" : "设为已完成")
                    Button {
                        guard editable, let checked = block.checked else { return }
                        focused = nil
                        todoEditor = .init(blockID: block.id, text: block.text, checked: checked)
                    } label: {
                        Text(verbatim: block.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint("编辑待办事项")
                }
            } else if block.kind == .divider {
                Divider().accessibilityLabel("分隔线")
            } else if block.kind == .link, let address = block.linkAddress {
                Button {
                    guard editable else { return }
                    focused = nil
                    linkEditor = .init(blockID: block.id, text: block.text, address: address)
                } label: {
                    FavoriteNoteDraftLinkRow(text: block.text, address: address)
                }
                .buttonStyle(.plain)
                .accessibilityHint("修改草稿链接，不会打开网页")
            } else if block.kind == .location, let reference = block.locationReference {
                Label("微信收藏位置", systemImage: "location")
                Text("收藏编号 \(reference.id) · 上传前核对原版本")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if block.kind == .pdf, mediaURLs[block.id] != nil, let name = block.originalName {
                Label("PDF 附件", systemImage: "doc")
                Text(verbatim: name).textSelection(.enabled)
            } else if let url = mediaURLs[block.id], block.kind != .pdf {
                Button { show(block) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        FavoriteNoteThumbnail(url: url, isVideo: block.kind == .video)
                        Label(block.kind == .video ? "播放视频" : "查看图片",
                              systemImage: block.kind == .video ? "play.rectangle" : "photo")
                            .font(.subheadline)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Label("附件不可用", systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("\(index + 1) · \(blockKindLabel(block.kind))")
                Spacer()
                Menu {
                    if index > 0 { Button("上移", systemImage: "arrow.up") { move(block.id, offset: -1) } }
                    if index + 1 < blocks.count {
                        Button("下移", systemImage: "arrow.down") { move(block.id, offset: 1) }
                    }
                    Button("移除内容块", systemImage: "trash", role: .destructive) {
                        if editable { blocks.removeAll { $0.id == block.id } }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.body).padding(.vertical, 4)
                }
                .accessibilityLabel("内容块操作")
            }
        }
        .disabled(!editable)
    }

    private func blockKindLabel(_ kind: NoteDraft.Block.Kind) -> String {
        switch kind {
        case .text: "文字"
        case .todo: "待办"
        case .divider: "分隔线"
        case .location: "位置"
        case .link: "网页链接"
        case .photo: "图片"
        case .video: "视频"
        case .pdf: "PDF"
        }
    }

    private func saveLink(_ editor: LinkEditor, text: String, address: String) {
        guard editable, linkEditor?.id == editor.id, FavoriteNoteWebLink.validLabel(text),
              let effective = FavoriteNoteWebLink.address(address),
              text.utf8.count + effective.absoluteString.utf8.count <= authorBudget(excluding: editor.blockID) else { return }
        if let id = editor.blockID {
            guard let index = blocks.firstIndex(where: { $0.id == id }), blocks[index].kind == .link else { return }
            blocks[index].text = text
            blocks[index].linkAddress = effective.absoluteString
        } else {
            guard hasRoom else { return }
            blocks.append(.link(text: text, address: effective.absoluteString))
        }
        linkEditor = nil
    }

    private func addLocation(_ reference: CloudFavoriteLocationReference) {
        guard editable, choosingLocation, hasRoomForLocation, reference.valid,
              locationChoices().contains(where: { $0.locationCopyReference == reference }) else {
            if active { issue = "该位置收藏已不可选。请先同步，再重新选择。" }
            choosingLocation = false
            return
        }
        blocks.append(.location(reference))
        choosingLocation = false
    }

    private func authorBudget(excluding id: UUID?) -> Int {
        let used = blocks.reduce(title.utf8.count) { count, block in
            guard block.id != id, [.text, .todo, .link].contains(block.kind) else { return count }
            return count + block.text.utf8.count + (block.linkAddress?.utf8.count ?? 0)
        }
        return max(0, FavoriteNoteStructure.maxTaskBytes - used)
    }

    private func saveTodo(_ editor: TodoEditor, text: String, checked: Bool) {
        guard editable, todoEditor?.id == editor.id,
              FavoriteNoteStructure.validTodo(text, maximum: authorBudget(excluding: editor.blockID)) else { return }
        if let id = editor.blockID {
            guard let slot = blocks.firstIndex(where: { $0.id == id }), blocks[slot].kind == .todo else { return }
            blocks[slot].text = text
            blocks[slot].checked = checked
        } else {
            guard hasRoom else { return }
            blocks.append(.todo(text: text, checked: checked))
        }
        todoEditor = nil
    }

    private func move(_ id: UUID, offset: Int) {
        guard editable, let current = blocks.firstIndex(where: { $0.id == id }),
              blocks.indices.contains(current + offset) else { return }
        focused = nil
        blocks.swapAt(current, current + offset)
    }

    private func show(_ block: NoteDraft.Block) {
        guard editable, block.kind == .photo || block.kind == .video, let checkpoint else { return }
        do {
            // Existing attachments are handed to the preview only after a
            // current, account-bound manifest lookup.
            let url = try store.mediaURL(for: block, in: checkpoint)
            preview = Preview(id: block.id, url: url, isVideo: block.kind == .video)
        } catch { issue = "无法打开草稿中的附件。" }
    }

    private func recordEdits() throws -> NoteDraft {
        let saved: NoteDraft
        if var current = checkpoint {
            if !dirty { return current }
            current.title = title; current.blocks = blocks
            saved = try store.save(current)
        } else {
            saved = try store.create(title: title, blocks: blocks)
        }
        apply(saved)
        return saved
    }

    private func apply(_ saved: NoteDraft) {
        checkpoint = saved
        title = saved.title
        blocks = saved.blocks
        refreshMediaURLs()
    }

    private func refreshMediaURLs() {
        guard active, let checkpoint else { mediaURLs = [:]; return }
        mediaURLs = (try? store.mediaURLs(in: checkpoint)) ?? [:]
    }

    private func takePicker(_ item: PhotosPickerItem, as kind: NoteDraft.MediaKind) {
        addMedia(kind) {
            let file: DiskOutgoingFile?
            switch kind {
            case .photo: file = try await item.loadTransferable(type: DraftPhotoSelection.self)?.file
            case .video: file = try await item.loadTransferable(type: DraftMovieSelection.self)?.file
            case .pdf: throw CocoaError(.fileReadUnsupportedScheme)
            }
            guard let file else { throw CocoaError(.fileReadCorruptFile) }
            return (file.staging.url, file)
        }
    }

    private func addMedia(_ kind: NoteDraft.MediaKind,
                          source: @escaping @MainActor () async throws -> (URL, DiskOutgoingFile?)) {
        guard editable && hasRoom else { return }
        focused = nil
        importing = Task { @MainActor in
            defer { importing = nil }
            var temporaryEmptyDraft: NoteDraft?
            defer {
                if let temporaryEmptyDraft, active, (try? store.delete(temporaryEmptyDraft)) != nil,
                   checkpoint?.id == temporaryEmptyDraft.id {
                    checkpoint = nil
                    mediaURLs = [:]
                }
            }
            do {
                let (url, retaining) = try await source()
                defer { withExtendedLifetime(retaining) {} }
                try Task.checkCancellation()
                guard active else { return }
                let disposable = checkpoint == nil && !hasContent
                let current = try recordEdits()
                if disposable { temporaryEmptyDraft = current }
                let saved = try await store.insertMedia(into: current, from: url, kind: kind, at: nil) {
                    active && !Task.isCancelled
                }
                temporaryEmptyDraft = nil
                if active && !Task.isCancelled { apply(saved) }
            } catch is CancellationError {
                // Successfully committed imports are never replayed.
            } catch {
                if active { issue = "未能导入。请检查文件格式、大小和可用储存空间。" }
            }
        }
    }

    private static func limit(_ text: String, bytes: Int) -> String {
        if text.utf8.count <= bytes { return text }
        var value = String()
        var size = 0
        for character in text {
            let count = String(character).utf8.count
            guard count <= bytes - size else { break }
            value.append(character); size += count
        }
        return value
    }
}

private struct FavoriteNoteDraftLinkRow: View {
    let text: String
    let address: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label { Text(verbatim: text) } icon: { Image(systemName: "link") }
            Text(verbatim: FavoriteNoteWebLink.address(address)?.absoluteString ?? address)
                .font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

@MainActor
private struct FavoriteNoteDraftLinkEditor: View {
    let editing: Bool
    let maximum: Int
    let save: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var address: String

    init(text: String, address: String, editing: Bool, maximum: Int, save: @escaping (String, String) -> Void) {
        self.editing = editing
        self.maximum = maximum
        self.save = save
        _text = State(initialValue: text)
        _address = State(initialValue: address)
    }

    private var confirmedAddress: URL? {
        guard FavoriteNoteWebLink.validLabel(text), let actual = FavoriteNoteWebLink.address(address),
              text.utf8.count + actual.absoluteString.utf8.count <= maximum else { return nil }
        return actual
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("链接显示文字", text: $text)
                    TextField("https://", text: $address).keyboardType(.URL)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityLabel("网页地址")
                } footer: {
                    Text("只接受 HTTP 或 HTTPS 地址；不会访问或生成网页预览。文字和地址合计可用 \(maximum) 字节。")
                }
                if let actual = FavoriteNoteWebLink.address(address) {
                    Section("实际地址") {
                        Text(verbatim: actual.absoluteString).textSelection(.enabled)
                        if actual.scheme == "http" { Label("此地址使用未加密的 HTTP。", systemImage: "exclamationmark.triangle") }
                    }
                }
            }
            .navigationTitle(editing ? "编辑草稿网页链接" : "添加网页链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard let live = confirmedAddress else { return }
                        save(text, live.absoluteString)
                    }
                    .disabled(confirmedAddress == nil)
                }
            }
        }
        .privacySensitive()
    }
}

@MainActor
struct FavoriteNoteDraftLocationPicker: View {
    let accountName: String
    let favorites: [CloudFavorite]
    let select: (CloudFavoriteLocationReference) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("来源微信账号", value: accountName)
                } footer: {
                    Text("只选用已同步的微信位置收藏。位置详情将在上传确认时重新读取。")
                }
                let visible = favorites.filter { $0.matchesSearch(query.trimmingCharacters(in: .whitespacesAndNewlines)) }
                if visible.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "没有已同步的位置收藏" : "没有匹配的位置收藏",
                                           systemImage: "location.slash")
                }
                ForEach(visible) { favorite in
                    if let reference = favorite.locationCopyReference {
                        Button { select(reference) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                if favorite.title.isEmpty { Text("位置收藏").foregroundStyle(.primary) }
                                else { Text(verbatim: favorite.title).foregroundStyle(.primary) }
                                if !favorite.preview.isEmpty {
                                    Text(verbatim: favorite.preview).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Text("收藏编号 \(reference.id)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "搜索已同步的位置收藏")
            .navigationTitle("选择收藏位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .privacySensitive()
    }
}

struct FavoriteNoteReadOnlyTodo: View {
    let text: String
    let checked: Bool

    var body: some View {
        Label {
            Text(verbatim: text.isEmpty ? " " : text).textSelection(.enabled)
        } icon: {
            Image(systemName: checked ? "checkmark.square.fill" : "square").accessibilityHidden(true)
        }
        .accessibilityValue(checked ? "已完成" : "未完成")
    }
}

@MainActor
private struct FavoriteNoteTodoEditor: View {
    let maximum: Int
    let existing: Bool
    let save: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var checked: Bool

    init(text: String, checked: Bool, maximum: Int, existing: Bool, save: @escaping (String, Bool) -> Void) {
        _text = State(initialValue: text)
        _checked = State(initialValue: checked)
        self.maximum = maximum
        self.existing = existing
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("待办内容", text: $text)
                    Toggle("已完成", isOn: $checked)
                } footer: {
                    if maximum > 0 {
                        Text("填写一行非空文字。当前可用 \(maximum) 字节。")
                    } else {
                        Text("笔记文字已达上限，请先缩短其他内容。")
                    }
                }
            }
            .navigationTitle(existing ? "编辑待办事项" : "添加待办事项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard FavoriteNoteStructure.validTodo(text, maximum: maximum) else { return }
                        save(text, checked)
                    }
                    .disabled(!FavoriteNoteStructure.validTodo(text, maximum: maximum))
                }
            }
        }
        .privacySensitive()
    }
}

/// Stage the reviewed protected draft. Admitted originals stay byte-exact;
/// HEIC/HEIF and MOV/M4V get separately reviewed, bounded upload copies.
enum MixedNoteUploadStaging {
    enum Issue: Error { case invalid }

    struct PreparedAsset: Sendable {
        let format: CloudFavoriteMixedNote.Format
        let original: Data
        let thumbnail: Data
        var byteCount: Int { original.count + thumbnail.count }
    }

    /// An editor may submit only these reviewed outgoing bytes. The source
    /// suffix describes why a separate compatible copy exists; it is not a
    /// filename, provider reference, or extra wire field.
    struct PreparedEditAsset: Sendable {
        let asset: PreparedAsset
        let sourceExtension: String
        var requiresCompatibilityCopy: Bool {
            ["heic", "heif", "mov", "m4v"].contains(sourceExtension)
        }
    }

    struct PreparedPDF: Sendable {
        let name: String
        let original: Data
        var byteCount: Int { original.count }
    }

    /// Provider access is scoped to a single bounded copy. A file selection
    /// never creates a draft and never retains a provider URL after review.
    static func copySelection(_ url: URL, kind expected: CloudFavoriteNoteMedia.Kind? = nil,
                              maximumBytes: Int = CloudFavoriteMixedNote.maxMediaBytes) throws -> DiskOutgoingFile {
        let ext = url.pathExtension.lowercased()
        let kind: CloudFavoriteNoteMedia.Kind = ext == "mp4" ? .video : .image
        guard expected == nil || expected == kind,
              let format = CloudFavoriteMixedNote.Format(extension: ext, kind: kind), maximumBytes > 0
        else { throw Issue.invalid }
        return try .stage(url, name: "note-original." + format.rawValue, minimum: 1,
                          maximum: min(format.kind.maxBytes, UInt64(maximumBytes)))
    }

    static func prepareSelectedURL(_ url: URL, maximumBytes: Int) async throws -> PreparedAsset {
        let worker = Task.detached(priority: .userInitiated) {
            let file = try copySelection(url, maximumBytes: maximumBytes)
            return try await freezeSelection(file, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    static func prepareSelectedPDF(_ url: URL, maximumBytes: Int) async throws -> PreparedPDF {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { () throws -> PreparedPDF in
            let name = url.lastPathComponent
            let budget = min(maximumBytes, FavoriteNotePDF.maxBytes)
            guard url.isFileURL, FavoriteNotePDF.validName(name), budget >= FavoriteNotePDF.minBytes
            else { throw Issue.invalid }
            let file = try DiskOutgoingFile.stage(url, name: "note-original.pdf",
                minimum: UInt64(FavoriteNotePDF.minBytes), maximum: UInt64(budget))
            guard file.staging.ready, let count = Int(exactly: file.staging.expectedBytes),
                  (FavoriteNotePDF.minBytes...budget).contains(count) else { throw Issue.invalid }
            let original = try originalBytes(file.staging.url, size: count)
            let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            guard file.staging.ready, digest == file.sha256, FavoriteNotePDF.validEnvelope(original)
            else { throw Issue.invalid }
            try Task.checkCancellation()
            return .init(name: name, original: original)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    static func prepareSelectedFile(_ file: DiskOutgoingFile, maximumBytes: Int) async throws -> PreparedAsset {
        let worker = Task.detached(priority: .userInitiated) {
            try await freezeSelection(file, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    static func prepareSelectedEditURL(_ url: URL, maximumBytes: Int) async throws -> PreparedEditAsset {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let file = try copyEditSelection(url, maximumBytes: maximumBytes)
            return try await freezeEditSelection(file, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    static func prepareSelectedEditFile(_ file: DiskOutgoingFile, maximumBytes: Int) async throws -> PreparedEditAsset {
        let worker = Task.detached(priority: .userInitiated) {
            try await freezeEditSelection(file, maximumBytes: maximumBytes)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    static func copyEditSelection(_ url: URL, kind expected: CloudFavoriteNoteMedia.Kind? = nil,
                                  maximumBytes: Int = CloudFavoriteMixedNote.maxMediaBytes) throws -> DiskOutgoingFile {
        let ext = url.pathExtension.lowercased()
        let kind = editSelectionKind(ext)
        guard url.isFileURL, (2...CloudFavoriteMixedNote.maxMediaBytes).contains(maximumBytes),
              expected == nil || expected == kind,
              let format = CloudFavoriteNoteUploadAssetFormat(extension: ext, kind: kind)
        else { throw Issue.invalid }
        let budget = format.requiresCompatibilityCopy ? CloudFavoriteNoteUploadAssetFormat.maxCompatibilitySourceBytes : maximumBytes
        // A compatible source has its own decode/encode work cap. Only the
        // proposed JPEG/MP4 and thumbnail count towards the outgoing budget.
        return try .stage(url, name: "note-edit-source." + ext, minimum: 1, maximum: UInt64(budget), reserve: {
            guard let count = Int(exactly: $0) else { return false }
            return format.isPermittedSourceSize(count)
        })
    }

    private static func editSelectionKind(_ ext: String) -> CloudFavoriteNoteMedia.Kind {
        ["mp4", "mov", "m4v"].contains(ext) ? .video : .image
    }

    private static func freezeEditSelection(_ file: DiskOutgoingFile, maximumBytes: Int) async throws -> PreparedEditAsset {
        try Task.checkCancellation()
        let ext = file.staging.url.pathExtension
        guard file.staging.ready, (2...CloudFavoriteMixedNote.maxMediaBytes).contains(maximumBytes),
              let count = Int(exactly: file.staging.expectedBytes),
              let format = CloudFavoriteNoteUploadAssetFormat(extension: ext, kind: editSelectionKind(ext)),
              format.isPermittedSourceSize(count) else { throw Issue.invalid }
        let asset: PreparedAsset
        switch format {
        case .exact:
            asset = try await freezeSelection(file, maximumBytes: maximumBytes)
        case .compatibleImage:
            let source = try originalBytes(file.staging.url, size: count)
            guard file.staging.ready, SHA256.hash(data: source).map({ String(format: "%02x", $0) }).joined() == file.sha256
            else { throw Issue.invalid }
            let copy = try compatibilityImage(source, extensionName: ext, maximumBytes: maximumBytes)
            asset = try await prepareEncodedAsset(copy, format: .jpg, maximumBytes: maximumBytes)
        case .compatibleVideo:
            // Authenticate the exact private staged file before giving it to
            // the decoder, without loading a large MOV into memory.
            guard let source = try verifiedEditMovieSource(file) else { throw Issue.invalid }
            let copy = try await compatibilityMovie(file, extensionName: ext)
            var after = stat()
            guard file.staging.ready, fstat(file.staging.descriptor, &after) == 0,
                  sameEditMovieSource(source, after) else { throw Issue.invalid }
            asset = try await prepareEncodedAsset(copy, format: .mp4, maximumBytes: maximumBytes)
        }
        try Task.checkCancellation()
        return .init(asset: asset, sourceExtension: ext)
    }

    private static func verifiedEditMovieSource(_ file: DiskOutgoingFile) throws -> stat? {
        guard file.staging.ready else { return nil }
        let fd = file.staging.url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var original = stat(), before = stat(), after = stat()
        guard fstat(file.staging.descriptor, &original) == 0, fstat(fd, &before) == 0,
              before.st_ino == original.st_ino, before.st_dev == original.st_dev,
              before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1, before.st_mode & 0o077 == 0,
              UInt64(exactly: before.st_size) == file.staging.expectedBytes else { return nil }
        var remaining = file.staging.expectedBytes
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            let want = Int(min(remaining, 512 * 1024))
            guard let copied = try autoreleasepool(invoking: { () throws -> UInt64? in
                guard let part = try handle.read(upToCount: want), !part.isEmpty else { return nil }
                hash.update(data: part)
                return UInt64(part.count)
            }) else { return nil }
            remaining -= copied
        }
        guard try handle.read(upToCount: 1)?.isEmpty != false,
              fstat(fd, &after) == 0, sameEditMovieSource(before, after), file.staging.ready,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256
        else { return nil }
        return after
    }

    private static func sameEditMovieSource(_ before: stat, _ after: stat) -> Bool {
        before.st_ino == after.st_ino && before.st_dev == after.st_dev &&
            before.st_mode == after.st_mode && before.st_nlink == after.st_nlink && before.st_size == after.st_size &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private static func freezeSelection(_ file: DiskOutgoingFile, maximumBytes: Int) async throws -> PreparedAsset {
        let ext = file.staging.url.pathExtension
        guard file.staging.ready, let count = Int(exactly: file.staging.expectedBytes),
              let format = CloudFavoriteMixedNote.Format(extension: ext, kind: ext == "mp4" ? .video : .image)
        else { throw Issue.invalid }
        let result = try await prepareAsset(file.staging.url, size: count, format: format, maximumBytes: maximumBytes)
        let digest = SHA256.hash(data: result.original).map { String(format: "%02x", $0) }.joined()
        guard file.staging.ready, digest == file.sha256 else { throw Issue.invalid }
        try Task.checkCancellation()
        return result
    }

    private static func format(_ attachment: NoteDraftStore.CloudUploadSnapshot.Attachment)
        -> CloudFavoriteNoteUploadAssetFormat? {
        guard attachment.kind != .pdf else { return nil }
        return .init(extension: attachment.fileExtension, kind: attachment.kind == .photo ? .image : .video)
    }

    static func checkSnapshot(_ snapshot: NoteDraftStore.CloudUploadSnapshot) throws {
        var paragraphs: [String] = []
        var byteCount = 0
        var compatibilitySourceBytes = 0
        var assets = 0
        var linkBytes = 0
        var hasStructure = false
        for block in snapshot.blocks {
            switch block {
            case .text(_, let value): paragraphs.append(value)
            case .todo(_, let text, _):
                guard FavoriteNoteStructure.validTodo(text) else { throw Issue.invalid }
                paragraphs.append(text)
                hasStructure = true
            case .divider:
                hasStructure = true
            case .link(_, let text, let address):
                guard FavoriteNoteWebLink.validLabel(text), FavoriteNoteWebLink.address(address) != nil else { throw Issue.invalid }
                linkBytes += address.utf8.count
                guard linkBytes <= FavoriteNoteWebLink.maxTotalAddressBytes else { throw Issue.invalid }
                paragraphs.append(text)
                hasStructure = true
            case .location(_, let reference):
                guard reference.valid else { throw Issue.invalid }
                assets += 1
                hasStructure = true
            case .media(let attachment):
                if attachment.kind == .pdf {
                    guard attachment.fileExtension == "pdf", let name = attachment.originalName,
                          FavoriteNotePDF.validName(name),
                          (FavoriteNotePDF.minBytes...FavoriteNotePDF.maxBytes).contains(attachment.byteCount)
                    else { throw Issue.invalid }
                    byteCount += attachment.byteCount
                } else {
                    guard let format = format(attachment),
                          format.isPermittedSourceSize(attachment.byteCount) else { throw Issue.invalid }
                    if format.requiresCompatibilityCopy {
                        compatibilitySourceBytes += attachment.byteCount
                        guard compatibilitySourceBytes <= CloudFavoriteNoteUploadAssetFormat.maxCompatibilitySourceBytes
                        else { throw Issue.invalid }
                    } else {
                        byteCount += attachment.byteCount
                    }
                }
                assets += 1
            }
        }
        guard (1...64).contains(snapshot.blocks.count), assets <= CloudFavoriteMixedNote.maxAssets,
              assets > 0 || hasStructure,
              byteCount <= CloudFavoriteMixedNote.maxMediaBytes,
              snapshot.title.utf8.count + paragraphs.reduce(0, { $0 + $1.utf8.count }) + linkBytes <=
                  CloudFavoriteTextNote.maxBytes,
              CloudFavoriteMixedNote.validText(title: snapshot.title, paragraphs: paragraphs)
        else { throw Issue.invalid }
    }

    static func prepare(_ snapshot: NoteDraftStore.CloudUploadSnapshot,
                        locationCopies: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy] = [:]) async throws
        -> CloudFavoriteMixedNote {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { try await prepareAssets(snapshot, locationCopies: locationCopies) }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    private static func prepareAssets(_ snapshot: NoteDraftStore.CloudUploadSnapshot,
                                      locationCopies: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy]) async throws
        -> CloudFavoriteMixedNote {
        try checkSnapshot(snapshot)
        var blocks: [CloudFavoriteMixedNote.Block] = []
        var media: [Data] = []
        var byteCount = 0
        for block in snapshot.blocks {
            try Task.checkCancellation()
            switch block {
            case .text(_, let value):
                blocks.append(.text(value))
            case .todo(_, let text, let checked):
                blocks.append(.todo(text: text, checked: checked))
            case .divider:
                blocks.append(.divider)
            case .link(_, let text, let address):
                guard let validated = FavoriteNoteWebLink.address(address) else { throw Issue.invalid }
                blocks.append(.link(text: text, address: validated.absoluteString))
            case .location(_, let reference):
                guard let copy = locationCopies[reference], copy.reference == reference, copy.account == snapshot.account
                else { throw Issue.invalid }
                blocks.append(.location(copy))
            case .media(let attachment):
                if attachment.kind == .pdf {
                    guard let name = attachment.originalName, FavoriteNotePDF.validName(name),
                          attachment.byteCount <= CloudFavoriteMixedNote.maxMediaBytes - byteCount else { throw Issue.invalid }
                    let original = try originalBytes(attachment.url, size: attachment.byteCount)
                    guard FavoriteNotePDF.validEnvelope(original) else { throw Issue.invalid }
                    blocks.append(.file(name: name, original: media.count))
                    media.append(original)
                    byteCount += original.count
                    continue
                }
                guard let format = format(attachment) else { throw Issue.invalid }
                let remaining = CloudFavoriteMixedNote.maxMediaBytes - byteCount
                let asset: PreparedAsset
                if format.requiresCompatibilityCopy {
                    asset = try await prepareCompatibilityAsset(attachment, format: format, maximumBytes: remaining)
                } else {
                    asset = try await prepareAsset(attachment.url, size: attachment.byteCount, format: format.wireFormat,
                                                   maximumBytes: remaining)
                }
                byteCount += asset.byteCount
                blocks.append(.asset(asset.format, original: media.count, thumbnail: media.count + 1))
                media.append(asset.original)
                media.append(asset.thumbnail)
            }
        }
        try Task.checkCancellation()
        guard let prepared = CloudFavoriteMixedNote(account: snapshot.account, draftID: snapshot.draftID,
                   revision: snapshot.revision, title: snapshot.title, blocks: blocks, media: media)
        else { throw Issue.invalid }
        return prepared
    }

    private static func prepareCompatibilityAsset(_ attachment: NoteDraftStore.CloudUploadSnapshot.Attachment,
                                                  format: CloudFavoriteNoteUploadAssetFormat, maximumBytes: Int) async throws
        -> PreparedAsset {
        let extensionName = attachment.fileExtension
        guard maximumBytes > 1, format.requiresCompatibilityCopy, format.isPermittedSourceSize(attachment.byteCount),
              attachment.url.isFileURL, attachment.url.pathExtension.lowercased() == extensionName
        else { throw Issue.invalid }
        try Task.checkCancellation()
        let proposed: Data
        switch (format.wireFormat, extensionName) {
        case (.jpg, "heic"), (.jpg, "heif"):
            let source = try originalBytes(attachment.url, size: attachment.byteCount)
            proposed = try compatibilityImage(source, extensionName: extensionName, maximumBytes: maximumBytes)
        case (.mp4, "mov"), (.mp4, "m4v"):
            let length = UInt64(attachment.byteCount)
            let input = try DiskOutgoingFile.stage(attachment.url, name: "note-compatible-source." + extensionName,
                                                  minimum: length, maximum: length)
            guard input.staging.expectedBytes == length else { throw Issue.invalid }
            proposed = try await compatibilityMovie(input, extensionName: extensionName)
        default: throw Issue.invalid
        }
        try Task.checkCancellation()
        // Verify the exact proposed JPEG/MP4 and derive its thumbnail using
        // the same checks as an already supported original.
        return try await prepareEncodedAsset(proposed, format: format.wireFormat, maximumBytes: maximumBytes)
    }

    private static func compatibilityImage(_ source: Data, extensionName: String, maximumBytes: Int) throws -> Data {
        let expected: UTType = extensionName == "heic" ? .heic : .heif
        // ImageIO can identify a single-frame HEIF file as public.heic even
        // when the system does not declare HEIC a subtype of HEIF.
        let alternate: UTType = extensionName == "heic" ? .heif : .heic
        let frame = try checkedStillFrame(source, expected: expected, maximumDimension: 2560,
                                          allowSubtypes: true, alternate: alternate)
        try Task.checkCancellation()
        return try encodeJPEG(frame, maximumBytes: min(Int(CloudFavoriteNoteMedia.Kind.image.maxBytes), maximumBytes - 1),
                              qualities: [0.92, 0.82, 0.65, 0.45, 0.30])
    }

    private static func compatibilityMovie(_ input: DiskOutgoingFile, extensionName: String) async throws -> Data {
        guard try matchesCompatibilityMovie(input, extensionName: extensionName) else { throw Issue.invalid }
        // The existing local movie path forbids external references,
        // caps duration at 120 seconds and strips source metadata.
        let converted = try await PickedVideo.importStagedMovie(input)
        guard input.staging.ready, (1...OutgoingVideo.maxSeconds).contains(converted.payload.seconds)
        else { throw Issue.invalid }
        return converted.payload.movie
    }

    private static func matchesCompatibilityMovie(_ input: DiskOutgoingFile, extensionName: String) throws -> Bool {
        guard input.staging.ready else { return false }
        let descriptor = input.staging.url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard descriptor >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 512), data.count >= 16, input.staging.ready else { return false }
        let bytes = Array(data)
        if extensionName == "m4v" { return CloudFavoriteNoteMedia.validMP4Header(bytes[...]) }
        guard extensionName == "mov", bytes[4..<8].elementsEqual("ftyp".utf8),
              bytes[8..<12].elementsEqual("qt  ".utf8) else { return false }
        let headerSize = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        return (16...bytes.count).contains(headerSize) && (headerSize - 16).isMultiple(of: 4)
    }

    private static func prepareAsset(_ url: URL, size: Int, format: CloudFavoriteMixedNote.Format,
                                     maximumBytes: Int) async throws -> PreparedAsset {
        guard (1...Int(format.kind.maxBytes)).contains(size), size < maximumBytes else { throw Issue.invalid }
        try Task.checkCancellation()
        let original = try originalBytes(url, size: size)
        return try await prepareEncodedAsset(original, format: format, maximumBytes: maximumBytes)
    }

    private static func prepareEncodedAsset(_ original: Data, format: CloudFavoriteMixedNote.Format,
                                            maximumBytes: Int) async throws -> PreparedAsset {
        guard (1...Int(format.kind.maxBytes)).contains(original.count), original.count < maximumBytes
        else { throw Issue.invalid }
        try Task.checkCancellation()
        let frame: CGImage
        if format == .mp4 { frame = try await videoThumbnail(original) }
        else { frame = try stillThumbnail(original, format: format) }
        try Task.checkCancellation()
        let thumbnail = try jpegThumbnail(frame)
        guard thumbnail.count <= maximumBytes - original.count else { throw Issue.invalid }
        return .init(format: format, original: original, thumbnail: thumbnail)
    }

    private static func originalBytes(_ url: URL, size: Int) throws -> Data {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw Issue.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_mode & 0o077 == 0, before.st_size == size else { throw Issue.invalid }
        var bytes = Data()
        bytes.reserveCapacity(size)
        while bytes.count < size {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(256 * 1024, size - bytes.count)),
                  !chunk.isEmpty else { throw Issue.invalid }
            bytes.append(chunk)
        }
        guard try handle.read(upToCount: 1)?.isEmpty != false else { throw Issue.invalid }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_nlink == before.st_nlink, after.st_size == before.st_size,
              after.st_mode == before.st_mode,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw Issue.invalid }
        return bytes
    }

    private static func stillThumbnail(_ original: Data, format: CloudFavoriteMixedNote.Format) throws -> CGImage {
        let expected: UTType = format == .jpg ? .jpeg : .png
        if format == .jpg && !original.suffix(2).elementsEqual([0xff, 0xd9]) { throw Issue.invalid }
        return try checkedStillFrame(original, expected: expected, maximumDimension: 512)
    }

    private static func checkedStillFrame(_ original: Data, expected: UTType, maximumDimension: Int,
                                          allowSubtypes: Bool = false, alternate: UTType? = nil) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(original as CFData, [
            kCGImageSourceShouldCache: false
        ] as CFDictionary),
            CGImageSourceGetCount(source) == 1,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            let actual = CGImageSourceGetType(source),
            ((actual as String == expected.identifier || actual as String == alternate?.identifier) ||
                (allowSubtypes && UTType(actual as String)?.conforms(to: expected) == true)),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            (1...12_000).contains(width), (1...12_000).contains(height), width * height <= 80_000_000,
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        else { throw Issue.invalid }
        return image
    }

    private static func videoThumbnail(_ original: Data) async throws -> CGImage {
        guard CloudFavoriteNoteMedia.validMP4Header(Array(original.prefix(512))[...]) else { throw Issue.invalid }
        try Task.checkCancellation()
        let clip = try PrivateClip()
        defer { withExtendedLifetime(clip) {} }
        try clip.write(original, maxBytes: Int(CloudFavoriteNoteMedia.Kind.video.maxBytes))
        let asset = PrivateClip.localAsset(clip.url)
        guard try await asset.load(.isPlayable) else { throw Issue.invalid }
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard duration.isFinite, duration > 0, tracks.count == 1, let track = tracks.first else { throw Issue.invalid }
        let bounds = try await track.load(.naturalSize)
        let width = abs(bounds.width), height = abs(bounds.height)
        guard (1...16_384).contains(width), (1...16_384).contains(height), width * height <= 80_000_000
        else { throw Issue.invalid }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 512, height: 512)
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await generator.image(at: .zero).image
        } onCancel: { generator.cancelAllCGImageGeneration() }
    }

    private static func jpegThumbnail(_ frame: CGImage) throws -> Data {
        try encodeJPEG(frame, maximumBytes: CloudFavoriteMixedNote.maxThumbnailBytes, qualities: [0.82, 0.65, 0.45, 0.30])
    }

    private static func encodeJPEG(_ frame: CGImage, maximumBytes: Int, qualities: [Double]) throws -> Data {
        guard maximumBytes > 0 else { throw Issue.invalid }
        for quality in qualities {
            try Task.checkCancellation()
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw Issue.invalid }
            CGImageDestinationAddImage(destination, frame, [
                kCGImageDestinationLossyCompressionQuality: quality
            ] as CFDictionary)
            if CGImageDestinationFinalize(destination), (1...maximumBytes).contains(output.length) {
                return output as Data
            }
        }
        throw Issue.invalid
    }
}

struct CloudNotePhotoSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { value in
            Self(file: try MixedNoteUploadStaging.copySelection(value.file, kind: .image))
        }
    }
}

struct CloudNoteVideoSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { value in
            Self(file: try MixedNoteUploadStaging.copySelection(value.file, kind: .video))
        }
    }
}

struct CloudNoteEditPhotoSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { value in
            Self(file: try MixedNoteUploadStaging.copyEditSelection(value.file, kind: .image))
        }
    }
}

struct CloudNoteEditVideoSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { value in
            Self(file: try MixedNoteUploadStaging.copyEditSelection(value.file, kind: .video))
        }
    }
}

private struct DraftPhotoSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { value in
            Self(file: try stageDraftPicker(value.file, as: .photo))
        }
    }
}

private struct DraftMovieSelection: Transferable {
    let file: DiskOutgoingFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { value in
            Self(file: try stageDraftPicker(value.file, as: .video))
        }
    }
}

private func stageDraftPicker(_ url: URL, as kind: NoteDraft.MediaKind) throws -> DiskOutgoingFile {
    let ext = url.pathExtension.lowercased()
    let accepted: [String]
    switch kind {
    case .photo: accepted = ["jpg", "jpeg", "png", "heic", "heif"]
    case .video: accepted = ["mp4", "mov", "m4v"]
    case .pdf: throw CocoaError(.fileReadUnsupportedScheme)
    }
    guard accepted.contains(ext) else { throw CocoaError(.fileReadUnsupportedScheme) }
    return try .stage(url, name: "note-attachment." + ext, minimum: 1, maximum: UInt64(kind.maxBytes))
}

@MainActor
private struct FavoriteNoteThumbnail: View {
    let url: URL
    let isVideo: Bool
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
                    .accessibilityHidden(true)
            }
        }
        .task(id: url) {
            image = nil
            let thumbnail: CGImage?
            if isVideo {
                let generator = AVAssetImageGenerator(asset: PrivateClip.localAsset(url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 520, height: 520)
                thumbnail = try? await generator.image(at: .zero).image
            } else {
                thumbnail = await draftImage(url, maxPixels: 640)
            }
            guard !Task.isCancelled, let thumbnail else { return }
            image = UIImage(cgImage: thumbnail)
        }
    }
}

private func draftImage(_ url: URL, maxPixels: Int) async -> CGImage? {
    await Task.detached(priority: .userInitiated) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil as CGImage? }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }.value
}

@MainActor
private struct FavoriteNoteMediaPreview: View {
    let url: URL
    let isVideo: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var player: AVPlayer?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if scene != .active {
                    Color.clear
                } else if let player {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel("笔记图片")
                } else if failed {
                    ContentUnavailableView("附件无法预览", systemImage: "exclamationmark.circle")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(isVideo ? "草稿视频" : "草稿图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task {
            if isVideo {
                player = AVPlayer(playerItem: AVPlayerItem(asset: PrivateClip.localAsset(url)))
            } else {
                let thumbnail = await draftImage(url, maxPixels: 2048)
                guard !Task.isCancelled else { return }
                if let thumbnail { image = UIImage(cgImage: thumbnail) }
                else { failed = true }
            }
        }
        .onChange(of: scene) { _, phase in if phase != .active { player?.pause() } }
        .onDisappear { player?.pause() }
        .privacySensitive()
    }
}
