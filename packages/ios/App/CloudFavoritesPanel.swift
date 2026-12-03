import AVKit
import Darwin
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension NativeWorkspace {
    func readCloudFavorites(cursor: String, account expectedAccount: String, generation: UInt64,
                            lease request: UUID, in store: DemoStore) async throws -> CloudFavoritesPage {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, generation != 0, receptionGeneration == generation,
              account == expectedAccount, lease == request, CloudFavoritesCache.validKey(cursor) else {
            throw NativeIssue.unavailable
        }
        let reply = try await owner.call([
            "action": "cloud_favorites_page", "account": expectedAccount, "generation": generation, "cursor": cursor,
        ])
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount, lease == request,
              acceptsRead(reply, owner: owner, request: request), reply.kind == "cloud_favorites_page",
              reply.account == expectedAccount, let page = reply.cloudFavoritesPage else {
            throw NativeIssue.unavailable
        }
        return page
    }

    func readCloudFavoriteTagIndex(_ targets: [CloudFavoriteTagIndex.Target], generation: UInt64,
                                   in store: DemoStore) async throws -> CloudFavoriteTagIndex {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, generation != 0, receptionGeneration == generation,
              CloudFavoriteTagIndex.validTargets(targets) else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.call([
            "action": "cloud_favorite_tag_index", "account": expectedAccount, "generation": generation,
            "targets": targets.map { ["id": $0.id, "sequence": $0.sequence] },
        ])
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_tag_index", reply.account == expectedAccount,
              let index = reply.cloudFavoriteTagIndex, index.matches(targets)
        else { throw NativeIssue.unavailable }
        return index
    }

    func readCloudFavorite(_ id: UInt32, in store: DemoStore) async throws -> CloudFavoriteRecord {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, receptionGeneration != 0, id != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let generation = receptionGeneration
        let reply = try await owner.call([
            "action": "cloud_favorite_detail", "id": id, "account": account, "generation": generation,
        ])
        guard displayedFavoritesInbox === store, receptionGeneration == generation,
              acceptsRead(reply, owner: owner, request: request), reply.kind == "cloud_favorite_detail",
              reply.account == account, let record = reply.cloudFavoriteDetail, record.id == id,
              record.valid else { throw NativeIssue.unavailable }
        return record
    }

    func readCloudFavoriteChatRecord(_ id: UInt32, sequence: UInt32, revision: String, generation: UInt64,
                                     in store: DemoStore) async throws -> CloudFavoriteChatRecord {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, id > 0, sequence > 0, CloudFavoriteNoteBody.validRevision(revision),
              generation != 0, receptionGeneration == generation else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.call([
            "action": "cloud_favorite_chat_record", "account": expectedAccount, "generation": generation,
            "id": id, "sequence": sequence, "chat_record_revision": revision,
        ])
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              account == expectedAccount, receptionGeneration == generation,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_chat_record", reply.account == expectedAccount,
              let transcript = reply.cloudFavoriteChatRecord,
              transcript.matches(id: id, sequence: sequence, revision: revision) else { throw NativeIssue.unavailable }
        return transcript
    }

    func readCloudFavoriteChatRecordOriginal(_ transcript: CloudFavoriteChatRecord, entry: UInt8, generation: UInt64,
                                             into staging: AttachmentStaging, signal: FileTransferSignal,
                                             in store: DemoStore) async throws -> CloudFavoriteNoteMedia {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, generation > 0, receptionGeneration == generation,
              let original = transcript.openableOriginal(at: entry), staging.currentBytes == 0,
              staging.name == original.stagingName, staging.boundary == .exact(original.byteCount)
        else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.streamFile([
            "account": expectedAccount, "generation": generation, "id": transcript.id, "sequence": transcript.sequence,
            "chat_record_entry": entry, "chat_record_revision": transcript.revision,
        ], into: staging, kind: .favoriteNoteMedia, signal: signal)
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected, account == expectedAccount,
              receptionGeneration == generation, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_note_media", reply.account == expectedAccount,
              let receipt = reply.cloudFavoriteNoteMedia, receipt.matches(chatRecord: transcript, entry: entry),
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount)
        else { throw NativeIssue.unavailable }
        return receipt
    }

    func readCloudFavoriteNoteBody(_ id: UInt32, sequence: UInt32, generation: UInt64,
                                   in store: DemoStore) async throws -> CloudFavoriteNoteBody {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, id > 0, sequence > 0, generation != 0, receptionGeneration == generation
        else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.call([
            "action": "cloud_favorite_note_body", "account": expectedAccount, "generation": generation, "id": id,
            "sequence": sequence,
        ])
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_note_body", reply.account == expectedAccount,
              let body = reply.cloudFavoriteNoteBody, body.matches(id: id, sequence: sequence)
        else { throw NativeIssue.unavailable }
        return body
    }

    func readCloudFavoriteNoteMedia(_ id: UInt32, sequence: UInt32, position: UInt8,
                                    kind: CloudFavoriteNoteMedia.Kind, generation: UInt64,
                                    into staging: AttachmentStaging, signal: FileTransferSignal,
                                    in store: DemoStore) async throws -> CloudFavoriteNoteMedia {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, id > 0, sequence > 0, (1...64).contains(position),
              kind.block(position: position) != nil,
              generation != 0, receptionGeneration == generation, staging.currentBytes == 0,
              staging.name == kind.stagingName, staging.boundary == .atMost(CloudFavoriteNoteMedia.maxBytes)
        else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.streamFile([
            "account": expectedAccount, "generation": generation, "id": id, "sequence": sequence, "position": position,
        ], into: staging, kind: .favoriteNoteMedia, signal: signal)
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_note_media", reply.account == expectedAccount,
              let receipt = reply.cloudFavoriteNoteMedia,
              receipt.matches(id: id, sequence: sequence, position: position, kind: kind),
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount)
        else { throw NativeIssue.unavailable }
        return receipt
    }

    func readCloudFavoriteNoteAttachment(_ id: UInt32, sequence: UInt32, index: UInt8,
                                         revision: String, kind: CloudFavoriteNoteMedia.Kind,
                                         advertisedBytes: UInt64, generation: UInt64,
                                         into staging: AttachmentStaging, signal: FileTransferSignal,
                                         in store: DemoStore) async throws -> CloudFavoriteNoteMedia {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, id > 0, sequence > 0, index < 64,
              CloudFavoriteNoteBody.validRevision(revision), kind == .file || kind == .voice,
              (1...kind.maxBytes).contains(advertisedBytes),
              generation != 0, receptionGeneration == generation, staging.currentBytes == 0,
              staging.boundary == .exact(advertisedBytes)
        else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.streamFile([
            "account": expectedAccount, "generation": generation, "id": id, "sequence": sequence,
            "attachment_block": index, "resource_revision": revision,
        ], into: staging, kind: .favoriteNoteMedia, signal: signal)
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_note_media", reply.account == expectedAccount,
              let receipt = reply.cloudFavoriteNoteMedia,
              receipt.matches(id: id, sequence: sequence, attachmentBlock: index, kind: kind,
                              advertisedBytes: advertisedBytes),
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount)
        else { throw NativeIssue.unavailable }
        return receipt
    }

    func readCloudFavoriteStandaloneMedia(_ id: UInt32, sequence: UInt32, original: CloudFavoriteStandaloneOriginal,
                                           generation: UInt64, into staging: AttachmentStaging,
                                           signal: FileTransferSignal, in store: DemoStore) async throws -> CloudFavoriteNoteMedia {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, id > 0, sequence > 0, original.valid,
              generation != 0, receptionGeneration == generation, staging.currentBytes == 0,
              staging.name == original.stagingName, staging.boundary == .exact(original.byteCount)
        else { throw NativeIssue.unavailable }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.streamFile([
            "account": expectedAccount, "generation": generation, "id": id, "sequence": sequence,
            "standalone_revision": original.revision,
        ], into: staging, kind: .favoriteNoteMedia, signal: signal)
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_note_media", reply.account == expectedAccount,
              let receipt = reply.cloudFavoriteNoteMedia,
              receipt.matches(id: id, sequence: sequence, standalone: original),
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount)
        else { throw NativeIssue.unavailable }
        return receipt
    }

    func readCloudFavoriteUploadProfile(generation: UInt64, in store: DemoStore) async throws -> CloudFavoriteUploadProfile {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, generation != 0, receptionGeneration == generation else {
            throw NativeIssue.unavailable
        }
        let request = lease
        let expectedAccount = account
        let reply = try await owner.call([
            "action": "cloud_favorite_upload_profile", "account": expectedAccount, "generation": generation,
        ])
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              receptionGeneration == generation, account == expectedAccount,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_upload_profile", reply.account == expectedAccount,
              let profile = reply.cloudFavoriteUploadProfile else {
            throw NativeIssue.unavailable
        }
        return profile
    }

    func writeCloudFavorite(_ command: CloudFavoriteCommand, in store: DemoStore,
                            transfer: FileTransferSignal? = nil) async throws -> CloudFavoriteOutcome {
        try await writeCloudFavoriteReceipt(command, in: store, transfer: transfer).outcome
    }

    func writeCloudFavoriteReceipt(_ command: CloudFavoriteCommand, in store: DemoStore,
                                   transfer: FileTransferSignal? = nil) async throws -> CloudFavoriteReceipt {
        let notSubmitted = CloudFavoriteReceipt(outcome: .notSubmitted, id: nil)
        let needsReview = CloudFavoriteReceipt(outcome: .needsReview, id: nil)
        let expectedAccount = account
        let binaryMedia = command.binaryMedia
        guard (binaryMedia != nil) == (transfer != nil) else { return notSubmitted }
        guard !Task.isCancelled, !cloudFavoritesWriting, displayedFavoritesInbox === store,
              phase == .connected, let owner = link, receptionGeneration != 0,
              command.scopedAccount.map({ $0 == expectedAccount }) ?? true else { return notSubmitted }
        cloudFavoritesWriting = true
        defer { cloudFavoritesWriting = false }
        let request = lease
        let generation = receptionGeneration
        let cache = CloudFavoritesCache(account: expectedAccount)
        let review = try cache.begin(command)
        // If the app drops this reply, the durable review stays pending across restarts.
        let reply: NativeReply
        do {
            if let binaryMedia, let transfer {
                var control = command.payload(operation: review.operation)
                control["account"] = expectedAccount
                control["generation"] = generation
                reply = try await owner.sendFavoriteMixedNote(control: control, media: binaryMedia, signal: transfer)
            } else {
                reply = try await owner.call([
                    "action": "cloud_favorite_write", "account": expectedAccount, "generation": generation,
                    "command": command.payload(operation: review.operation),
                ])
            }
        } catch { return needsReview }
        guard !Task.isCancelled, displayedFavoritesInbox === store, receptionGeneration == generation,
              account == expectedAccount, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_write", reply.account == expectedAccount,
              let result = reply.cloudFavoriteWrite else { return needsReview }
        let noteIssue = result.admittedNoteSaveIssue(for: review.kind)
        let inlineIssue = result.admittedInlineSaveIssue(for: review.kind)
        if result.outcome == .accepted, review.singleDeleteTarget != nil {
            // A positive exact 403 reply acknowledges the request, not the
            // synced state. Keep the journal until its signed delta arrives.
            do { try cache.recordSingleDeleteAcknowledgement(review, receipt: result) }
            catch { return needsReview }
            return needsReview
        }
        if result.outcome == .accepted, review.batchDeleteSyncTargets != nil,
           result.deleteResults?.contains(where: { $0.deleted }) == true {
            do { try cache.recordBatchDeleteAcknowledgement(review, receipt: result) }
            catch { return needsReview }
            return .init(outcome: .needsReview, id: nil, deleteResults: result.deleteResults)
        }
        if result.outcome == .needsReview {
            if let targets = review.tagTargets, CloudFavoriteTagBatch.validUncertainty(result, targets: targets) {
                return .init(outcome: .needsReview, id: nil, tagResults: result.tagResults)
            }
            if review.note != nil {
                if let id = result.retainableNoteSaveAcknowledgement(for: review.kind) {
                    do {
                        try cache.retainAcknowledgedSaveID(review, id: id)
                        var persisted = review
                        persisted.acknowledgedID = id
                        if try cache.load().pending == persisted, noteIssue == .readbackUnconfirmed {
                            return .init(outcome: .needsReview, id: id, noteSaveIssue: .readbackUnconfirmed)
                        }
                    } catch { }
                    return needsReview
                }
                return .init(outcome: .needsReview, id: nil, noteSaveIssue: noteIssue)
            }
            if review.kind == "save_text" || review.kind == "save_link" {
                do {
                    if let id = try cache.recordInlineSaveAcknowledgement(review, receipt: result) {
                        return .init(outcome: .needsReview, id: id, inlineSaveIssue: inlineIssue)
                    }
                } catch { return needsReview }
                return .init(outcome: .needsReview, id: nil,
                             inlineSaveIssue: inlineIssue == .registrationUnconfirmed ? inlineIssue : nil)
            }
            if result.deleteResults == nil, result.tagResults == nil,
               let id = result.id, review.kind == "save_chat_visual" {
                try? cache.retainAcknowledgedSaveID(review, id: id)
            }
            return needsReview
        }
        do { try cache.finish(review, receipt: result) }
        catch { return needsReview }
        return .init(outcome: result.outcome, id: result.id, deleteResults: result.deleteResults,
                     tagResults: result.tagResults, noteSaveIssue: noteIssue, inlineSaveIssue: inlineIssue)
    }

}

@MainActor
struct CloudFavoritesPanel: View {
    let workspace: NativeWorkspace
    let inbox: DemoStore
    @Environment(\.scenePhase) private var scene
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var snapshot: CloudFavoritesCache.Snapshot?
    @State private var query = ""
    @State private var tagFilter: String?
    @State private var searchOptions = SearchOptions()
    @State private var searchOptionsRequest: SearchOptionsRequest?
    @State private var noteBodySearch: NoteBodySearchRun?
    @State private var readingNoteBodies = false
    @State private var stoppingNoteBodySearch = false
    @State private var running: Task<Void, Never>?
    @State private var syncProgress: SyncProgress?
    @State private var syncIncomplete = false
    @State private var syncWasStopped = false
    @State private var metadataProgress: MetadataProgress?
    @State private var metadataWasStopped = false
    @State private var deferredTagTargets: Set<CloudFavoriteTagIndex.Target> = []
    @State private var lastSyncedDelete: CloudFavoriteDeleteBatch.Target?
    @State private var lastSyncedBatchDeletes: [CloudFavoriteDeleteBatch.Target] = []
    @State private var failure: Failure?
    @State private var creating: CloudFavoriteEditor.Mode?
    @State private var reviewAlert = false
    @State private var acknowledgedLookup: Task<Void, Never>?
    @State private var acknowledgedLookupToken: UUID?
    @State private var acknowledgedLookupResult: AcknowledgedLookupResult?
    @State private var showingNoteDrafts = false
    @State private var selectingBatch: CloudFavoriteBatchMode?
    @State private var batchSelection = Set<CloudFavoriteDeleteBatch.Target>()
    @State private var batchReview: BatchReview?
    @State private var batchSelectionChanged = false

    private enum Failure { case cache, sync, tagIndex, full, cursorLoop, continuationLimit }
    private struct TagIndexScope: Equatable {
        let account: String
        let generation: UInt64
        let lease: UUID
    }
    private struct SyncProgress {
        let scope: TagIndexScope
        var savedPages = 0
        var stopping = false
    }
    private struct MetadataProgress {
        let scope: TagIndexScope
        let total: Int
        var processed = 0
        var stopping = false
    }
    private struct NoteBodySearchRun {
        static let batchLimit = 12
        let scope: TagIndexScope
        var result: CloudFavoriteNoteBodySearch
    }
    private struct SearchOptions: Equatable {
        var types: Set<Int32> = []
        var startDay: Date?
        var endDay: Date?
        var calendar = Calendar.current

        var dateRange: CloudFavoriteDateRange? {
            CloudFavoriteDateRange(startDay: startDay, endDay: endDay, calendar: calendar)
        }
        var valid: Bool { startDay == nil && endDay == nil || dateRange != nil }
        var typeCount: Int { Set(types.map(SearchType.groupedID)).count }

        func displayDay(_ day: Date) -> String {
            var format = Date.FormatStyle(date: .numeric, time: .omitted)
            format.calendar = calendar
            format.timeZone = calendar.timeZone
            return day.formatted(format)
        }
    }
    private struct SearchType: Identifiable {
        static let limit = 64
        let id: Int32
        let name: String

        static func groupedID(_ type: Int32) -> Int32 { type == 16 ? 4 : type }
        var rawTypes: Set<Int32> { id == 4 ? [4, 16] : [id] }
    }
    private struct SearchOptionsRequest: Identifiable {
        let id = UUID()
        let account: String
        let types: [SearchType]
        let hasMoreTypes: Bool
        let initial: SearchOptions
    }
    private struct AcknowledgedLookupTarget: Equatable {
        let scope: TagIndexScope
        let review: CloudFavoritesCache.Review
        let id: UInt32
    }
    private struct AcknowledgedLookupResult {
        let target: AcknowledgedLookupTarget
        // nil means transport or readback unavailable, not that it is absent.
        let deleted: Bool?

        var message: String {
            switch deleted {
            case .some(false): "已读回此编号的收藏，但未核实是否与原提交内容一致；结果仍待确认。"
            case .some(true): "微信显示此编号的收藏已删除；原操作结果仍待确认。"
            case nil: "未能读回此编号的收藏；结果仍待确认。"
            }
        }
    }
    private struct BatchReview: Identifiable {
        let id = UUID()
        let scope: TagIndexScope
        let mode: CloudFavoriteBatchMode
        let targets: [CloudFavoriteDeleteBatch.Target]
        let rows: [CloudFavoriteBatchRow]
        let search: CloudFavoriteSearchFilter
    }

    private var tagIndexScope: TagIndexScope? {
        guard active, workspace.phase == .connected, workspace.receptionGeneration != 0 else { return nil }
        return .init(account: workspace.account, generation: workspace.receptionGeneration, lease: workspace.lease)
    }
    private var active: Bool { scene == .active && workspace.displayedFavoritesInbox === inbox }
    private var cacheAccount: String? { active ? workspace.account : nil }
    private var cache: CloudFavoritesCache { .init(account: workspace.account) }
    private var currentSnapshot: CloudFavoritesCache.Snapshot? {
        guard let snapshot, snapshot.account == cacheAccount else { return nil }
        return snapshot
    }
    private var currentSyncProgress: SyncProgress? {
        guard let syncProgress, syncProgress.scope == tagIndexScope else { return nil }
        return syncProgress
    }
    private var currentMetadataProgress: MetadataProgress? {
        guard let metadataProgress, metadataProgress.scope == tagIndexScope else { return nil }
        return metadataProgress
    }
    private var lastVerifiedDeleteID: UInt32? {
        guard let lastSyncedDelete, let row = currentSnapshot?.records[lastSyncedDelete.id],
              row.deleted, row.sequence > lastSyncedDelete.sequence, row.syncDeletion == true else { return nil }
        return lastSyncedDelete.id
    }
    private var lastVerifiedBatchDeleteCount: Int? {
        guard !lastSyncedBatchDeletes.isEmpty,
              currentSnapshot?.confirmedBatchDeletionIDs(lastSyncedBatchDeletes).count == lastSyncedBatchDeletes.count
        else { return nil }
        return lastSyncedBatchDeletes.count
    }
    private var search: CloudFavoriteSearchFilter {
        .init(query: query, types: searchOptions.types, exactTag: tagFilter, dateRange: searchOptions.dateRange)
    }
    private var currentNoteBodySearch: NoteBodySearchRun? {
        guard let noteBodySearch, noteBodySearch.scope == tagIndexScope, noteBodySearch.result.filter == search
        else { return nil }
        return noteBodySearch
    }
    private var canSearchNoteBodies: Bool {
        tagIndexScope != nil && currentSnapshot?.updated != nil && failure != .cache &&
            running == nil && acknowledgedLookup == nil && !workspace.cloudFavoritesWriting && selectingBatch == nil
    }
    private var acknowledgedLookupTarget: AcknowledgedLookupTarget? {
        guard let scope = tagIndexScope, let review = currentSnapshot?.pending, let id = review.acknowledgedSaveID
        else { return nil }
        return .init(scope: scope, review: review, id: id)
    }
    private var canWrite: Bool {
        tagIndexScope != nil && running == nil && !workspace.cloudFavoritesWriting &&
            currentSnapshot != nil && currentSnapshot?.pending == nil && failure != .cache
    }

    var body: some View {
        Group {
            if active { cloudList }
            else { ContentUnavailableView("微信收藏暂不可用", systemImage: "lock") }
        }
        .navigationTitle("收藏")
        .onChange(of: cacheAccount, initial: true) { _, current in
            running?.cancel()
            clearNoteBodySearch()
            snapshot = nil
            query = ""; tagFilter = nil; searchOptions = .init(); searchOptionsRequest = nil
            syncIncomplete = false; syncWasStopped = false; failure = nil
            metadataWasStopped = false
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
            creating = nil; reviewAlert = false
            if current != nil { recoverCache() }
        }
        .onChange(of: tagIndexScope) { _, current in
            running?.cancel()
            clearNoteBodySearch()
            deferredTagTargets.removeAll()
            metadataWasStopped = false
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
            cancelBatch()
            if let current, currentSnapshot?.account == current.account { recoverCache() }
        }
        .onChange(of: acknowledgedLookupTarget) { _, _ in cancelAcknowledgedLookup() }
        .onChange(of: search) {
            batchSelection.removeAll()
            clearNoteBodySearch()
        }
        .onChange(of: currentSnapshot?.updated) {
            if selectingBatch != nil { batchSelection.removeAll() }
        }
        .onDisappear {
            running?.cancel()
            cancelBatch()
            cancelAcknowledgedLookup()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("文字") { creating = .text }.disabled(!canWrite)
                    Button("网页") { creating = .link }.disabled(!canWrite)
                    Button("笔记草稿") { if active { showingNoteDrafts = true } }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建收藏或笔记草稿")
                .disabled(!active)
            }
        }
        .navigationDestination(isPresented: $showingNoteDrafts) { noteDrafts }
        .sheet(item: $creating) { mode in
            if active {
                CloudFavoriteEditor(mode: mode, account: workspace.accountDisplayName, initial: "") { draft in
                    if currentSnapshot?.pending != nil { throw CloudFavoritesCache.Issue.pendingWrite }
                    switch draft {
                    case .text(let text): return try await submitReceipt(.saveText(text))
                    case .link(let title, let address): return try await submitReceipt(.saveLink(title: title, address: address))
                    case .tags: return .init(outcome: .notSubmitted, id: nil)
                    }
                }
            }
        }
        .sheet(item: $searchOptionsRequest) { request in
            if cacheAccount == request.account {
                SearchOptionsSheet(request: request) { options in
                    let offeredTypes = request.types.reduce(into: Set<Int32>()) { $0.formUnion($1.rawTypes) }
                    guard cacheAccount == request.account, searchOptionsRequest?.id == request.id, options.valid,
                          options.typeCount <= SearchType.limit, options.types.isSubset(of: offeredTypes) else { return }
                    if searchOptions != options {
                        batchSelection.removeAll()
                        searchOptions = options
                    }
                }
            }
        }
        .sheet(item: $batchReview) { review in
            if isCurrentBatchScope(review) {
                CloudFavoriteBatchSheet(mode: review.mode, account: review.scope.account, rows: review.rows,
                                        current: { isCurrentBatchScope(review) },
                                        synchronizedDeletes: {
                                            guard isCurrentBatchScope(review), review.mode == .delete else { return [] }
                                            return currentSnapshot?.confirmedBatchDeletionIDs(review.targets) ?? []
                                        }) { tags in
                    try await submitBatch(review, tags: tags)
                }
            }
        }
        .alert("未提交批量操作", isPresented: $batchSelectionChanged) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("部分所选收藏或筛选条件已变化，请刷新列表后重新选择。")
        }
        .alert("已在微信核对上次结果？", isPresented: $reviewAlert, presenting: currentSnapshot?.pending) { record in
            Button("已核对，解除锁定") {
                guard currentSnapshot?.pending == record, !workspace.cloudFavoritesWriting, running == nil,
                      acknowledgedLookup == nil else { return }
                do { try cache.acknowledgeUncertainty(record); recoverCache() }
                catch { recoverCache(); if failure == nil { failure = .sync } }
            }
            Button("取消", role: .cancel) {}
        } message: { record in
            if let targets = record.batchDeleteSyncTargets {
                let confirmed = currentSnapshot?.confirmedBatchDeletionIDs(targets).count ?? 0
                Text("请先同步，或在官方微信核对剩余 \(targets.count - confirmed) 项。解除锁定不会补记删除成功或重新提交。")
            } else if let targets = record.deleteTargets {
                Text("请先在官方微信核对这 \(targets.count) 项收藏是否删除。解除锁定不会重发，这些已选版本也不会再次批量提交。")
            } else if let targets = record.tagTargets {
                Text("请先在官方微信核对这 \(targets.count) 项收藏上的标签。解除锁定不会重发；只有同步到更新版本后，才能再次批量添加标签。")
            } else if record.chatVisualSourceID != nil {
                Text("请先在官方微信核对原件是否进入收藏。解除锁定不会重发；这条聊天消息的原件不会再次提交。")
            } else if let target = record.singleDeleteTarget {
                Text("请先同步，或在官方微信核对编号 \(target.id) 的收藏。解除锁定不会标记删除成功，也不会重新提交。")
            } else if record.note != nil {
                if record.acknowledgedID != nil {
                    Text("微信已返回收藏编号，但尚未核实内容。请先在官方微信核对；解除锁定后，这条草稿仍不会再次上传。")
                } else {
                    Text("请先在官方微信核对笔记。解除锁定允许其他收藏操作，但这条草稿不会再上传，以免出现重复收藏。")
                }
            } else if record.expectedSequence != nil {
                Text("请先在官方微信核对这条笔记。解除锁定允许其他收藏操作，但此版本不会重新提交。读取到更新版本后，才可继续编辑。")
            } else if record.isInlineSave && record.acknowledgedID != nil {
                Text("微信已返回收藏编号，但尚未读回并核实内容。请先在官方微信核对；解除锁定不会重发。")
            } else if let id = record.target, ["tags", "edit_text", "edit_link"].contains(record.kind) {
                Text("请先在官方微信核对编号 \(id) 的原收藏是否显示预期修改。解除锁定不会重新提交。")
            } else {
                Text("请先在官方微信确认是否已成功。解除锁定只清除本机的待确认记录，不会重发。")
            }
        }
    }

    private var cloudList: some View {
        List {
            Section {
                Button(action: startManualSync) {
                    if let progress = currentSyncProgress {
                        ProgressView("本次已保存 \(progress.savedPages) 页")
                    } else if let pending = currentSnapshot?.pending,
                              pending.singleDeleteTarget != nil || pending.batchDeleteSyncTargets != nil {
                        Label(currentSnapshot?.more == true ? "继续同步并核对删除" : "同步核对删除",
                              systemImage: "arrow.clockwise")
                    } else {
                        Label(currentSnapshot?.more == true ? "继续同步" : "同步微信收藏", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(running != nil || acknowledgedLookup != nil || workspace.cloudFavoritesWriting ||
                          tagIndexScope == nil ||
                          failure == .cache || failure == .full)
                if let progress = currentSyncProgress {
                    Button(role: .cancel, action: stopSync) {
                        Label(progress.stopping ? "正在停止同步…" : "停止同步", systemImage: "stop.circle")
                    }
                    .disabled(progress.stopping)
                }
                if let progress = currentMetadataProgress {
                    ProgressView(value: Double(progress.processed), total: Double(progress.total)) {
                        Text("正在补全标签、收藏日期和笔记摘要")
                    } currentValueLabel: {
                        Text("已处理 \(progress.processed) / \(progress.total) 项")
                    }
                    Button(role: .cancel, action: stopTagIndex) {
                        Label(progress.stopping ? "正在停止补全…" : "停止补全", systemImage: "stop.circle")
                    }
                    .disabled(progress.stopping)
                } else if let current = currentSnapshot, current.missingMetadataIndexCount > 0 {
                    Button { startTagIndex() } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(metadataWasStopped ? "继续补全标签、收藏日期和笔记摘要" : "补全标签、收藏日期和笔记摘要")
                                Text("\(current.missingMetadataIndexCount) 项待核对")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "tag") }
                    }
                    .disabled(running != nil || acknowledgedLookup != nil || workspace.cloudFavoritesWriting || tagIndexScope == nil ||
                              failure == .cache || failure == .full)
                    if metadataWasStopped {
                        Text("已停止补全，已保存的结果会保留。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let review = currentSnapshot?.pending, !workspace.cloudFavoritesWriting {
                    Button(review.kind == "delete" || review.kind == "delete_batch" ? "上次删除待确认" : "上次写入待确认") {
                        reviewAlert = review.valid
                    }
                        .disabled(running != nil || acknowledgedLookup != nil)
                    if let target = review.singleDeleteTarget {
                        LabeledContent("待核对的收藏编号", value: String(target.id))
                        Text(review.deleteAcknowledged == true
                             ? "微信已接受删除请求，等待同步确认。不会重新提交删除。"
                             : "删除结果待确认。可同步核对，不会重新提交删除。")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let targets = review.batchDeleteSyncTargets {
                        let confirmed = currentSnapshot?.confirmedBatchDeletionIDs(targets) ?? []
                        LabeledContent("批量删除已同步核对", value: "\(confirmed.count) / \(targets.count)")
                        let remaining = targets.filter { !confirmed.contains($0.id) }.map { String($0.id) }
                        if !remaining.isEmpty {
                            LabeledContent("待核对编号", value: remaining.joined(separator: "、"))
                                .font(.footnote)
                        }
                        if let accepted = review.batchDeleteAcknowledgedIDs, let requested = review.deleteTargets {
                            let refused = requested.count - accepted.count
                            Text(refused == 0
                                 ? "微信已接受全部请求，等待逐项同步核对。不会重新提交。"
                                 : "微信拒绝了 \(refused) 项请求；未核对的项目不会重新提交。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text("未取得可核对的逐项回执。继续同步只核对结果，不会重新提交。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else if let id = lastVerifiedDeleteID {
                    Label("已通过同步确认收藏 \(id) 已删除", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else if let count = lastVerifiedBatchDeleteCount {
                    Label("批量操作已同步确认 \(count) 项收藏删除", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                if let target = acknowledgedLookupTarget {
                    Button { lookupAcknowledgedSave(target) } label: {
                        if acknowledgedLookup != nil { ProgressView("正在向微信查询…") }
                        else { Label("按微信返回的编号查询", systemImage: "magnifyingglass") }
                    }
                    .disabled(running != nil || acknowledgedLookup != nil || workspace.cloudFavoritesWriting)
                    if let result = acknowledgedLookupResult, result.target == target {
                        LabeledContent("微信返回的收藏编号", value: String(target.id))
                        Text(result.message).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if workspace.phase != .connected {
                    Label("微信连接恢复后可同步", systemImage: "wifi.slash").foregroundStyle(.secondary)
                }
                if let failure {
                    switch failure {
                    case .cache: Label("无法读取这台设备上的云端收藏缓存。", systemImage: "exclamationmark.circle")
                    case .sync: Label("同步未完成，已保留上次成功读取的收藏。", systemImage: "exclamationmark.circle")
                    case .tagIndex:
                        Label("部分标签、收藏日期或笔记摘要未能核对。可重新补全，或先同步微信收藏。",
                              systemImage: "exclamationmark.circle")
                    case .full: Label("云端收藏缓存已满，已保留此前结果。", systemImage: "externaldrive.badge.exclamationmark")
                    case .cursorLoop:
                        Label("微信返回了重复分页，已停止同步并保留已保存的结果。", systemImage: "exclamationmark.circle")
                    case .continuationLimit:
                        Label("分页达到安全上限，已保留已保存的结果。", systemImage: "exclamationmark.circle")
                    }
                }
                inventoryStatus
            } header: {
                Text("微信云端收藏")
            } footer: {
                Text("输入时只在本机匹配已同步的标题、笔记摘要、其他摘要、类型和标签。笔记正文可单独搜索。")
            }
            if let current = currentSnapshot, current.updated != nil {
                savedRows(current)
            }
            Section {
                NavigationLink {
                    noteDrafts
                } label: {
                    Label("笔记草稿", systemImage: "note.text.badge.plus")
                }
            }
            Section {
                NavigationLink {
                    FavoritesPanel(workspace: workspace, inbox: inbox)
                } label: {
                    Label("本机收藏", systemImage: "iphone")
                }
            }
        }
        .searchable(text: $query, prompt: "搜索已同步的收藏或标签")
        .refreshable {
            if failure == .cache { recoverCache() }
            if failure != .cache {
                startManualSync()
                if currentSyncProgress != nil { await running?.value }
            }
        }
    }

    @ViewBuilder private var inventoryStatus: some View {
        if let current = currentSnapshot {
            if let when = current.updated {
                LabeledContent("最近保存分页") { Text(when, format: .dateTime.month().day().hour().minute()) }
            }
            if currentSyncProgress == nil {
                if syncWasStopped {
                    Label("已停止同步，已保存的分页会保留。", systemImage: "stop.circle").foregroundStyle(.secondary)
                }
                if current.more {
                    Label("还有更多收藏未同步", systemImage: "arrow.down.circle").foregroundStyle(.secondary)
                } else if syncIncomplete, !syncWasStopped, failure == nil {
                    Text("本轮同步尚未完成。").foregroundStyle(.secondary)
                } else if current.updated == nil, !syncIncomplete {
                    Text("尚未同步微信云端收藏。").foregroundStyle(.secondary)
                } else if current.updated != nil, !syncIncomplete {
                    Label("已完成此轮同步", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var searchOptionsRow: some View {
        Section {
            Button(action: openSearchOptions) {
                HStack {
                    Label("筛选收藏", systemImage: "line.3.horizontal.decrease")
                    Spacer()
                    if searchOptions.typeCount > 0 {
                        Text("已选 \(searchOptions.typeCount) 类").foregroundStyle(.secondary)
                    }
                }
            }
            if let start = searchOptions.startDay, let end = searchOptions.endDay {
                LabeledContent("收藏日期", value: "\(searchOptions.displayDay(start)) 至 \(searchOptions.displayDay(end))")
            } else if let start = searchOptions.startDay {
                LabeledContent("收藏日期", value: "自 \(searchOptions.displayDay(start)) 起")
            } else if let end = searchOptions.endDay {
                LabeledContent("收藏日期", value: "截至 \(searchOptions.displayDay(end))")
            }
        }
    }

    private func openSearchOptions() {
        guard let current = currentSnapshot, current.updated != nil else { return }
        var initial = searchOptions
        if initial.startDay == nil, initial.endDay == nil {
            initial.calendar = calendar
            initial.calendar.timeZone = timeZone
        }
        var names: [Int32: String] = [:]
        for record in current.records.values where !record.deleted {
            names[SearchType.groupedID(record.type)] = record.typeTitle
        }
        let offered = Set(names.keys.sorted().prefix(SearchType.limit)).union(initial.types.map(SearchType.groupedID))
        let nameCounts = Dictionary(grouping: offered.compactMap { names[$0] }, by: { $0 })
        let choices = offered.sorted().map { id -> SearchType in
            let base = id == 4 ? "视频" : names[id]
            let label: String
            if let base {
                label = id != 4 && (base == "其他收藏" || (nameCounts[base]?.count ?? 0) > 1) ? "\(base)（\(id)）" : base
            } else {
                label = "类型 \(id)（当前未显示）"
            }
            return .init(id: id, name: label)
        }
        searchOptionsRequest = .init(account: current.account, types: choices,
                                     hasMoreTypes: !Set(names.keys).isSubset(of: offered), initial: initial)
    }

    private func syncedLocations(for account: String) -> [CloudFavorite] {
        guard let current = currentSnapshot, current.account == account else { return [] }
        return current.favorites.filter { $0.locationCopyReference != nil }
    }

    private func reviewedLocation(_ reference: CloudFavoriteLocationReference, account: String,
                                  generation: UInt64) async throws -> CloudFavoriteLocationCopy {
        guard active, !Task.isCancelled, workspace.account == account, generation != 0, reference.valid,
              workspace.receptionGeneration == generation else { throw NativeIssue.unavailable }
        let lease = workspace.lease
        let record = try await workspace.readCloudFavorite(reference.id, in: inbox)
        guard active, !Task.isCancelled, workspace.account == account, workspace.lease == lease,
              workspace.receptionGeneration == generation,
              let copy = CloudFavoriteLocationCopy(account: account, reference: reference, record: record)
        else { throw NativeIssue.unavailable }
        return copy
    }

    private var noteDrafts: some View {
        let account = workspace.account
        return FavoriteNoteDraftsPanel(
            store: NoteDraftStore(account: account),
            displayed: { workspace.account == account && workspace.displayedFavoritesInbox === inbox },
            uploadProfileGeneration: {
                guard active, workspace.phase == .connected, workspace.receptionGeneration != 0 else { return nil }
                return workspace.receptionGeneration
            },
            checkUploadProfile: { generation in
                guard active else { throw NativeIssue.unavailable }
                return try await workspace.readCloudFavoriteUploadProfile(generation: generation, in: inbox)
            },
            connectedAccountName: { workspace.accountDisplayName },
            locationChoices: { syncedLocations(for: account) },
            reviewLocation: { reference, generation in
                try await reviewedLocation(reference, account: account, generation: generation)
            },
            canSubmitTextNote: { canWrite },
            noteStatus: { currentSnapshot?.noteStatus($0) ?? .available },
            submitTextNote: { note, generation in
                guard active, generation != 0, workspace.receptionGeneration == generation,
                      note.account == workspace.account else { return .init(outcome: .notSubmitted, id: nil) }
                return try await submitReceipt(.saveNote(note))
            },
            submitMixedNote: { note, generation, signal in
                guard active, generation != 0, workspace.receptionGeneration == generation,
                      note.account == workspace.account else { return .init(outcome: .notSubmitted, id: nil) }
                return try await submitReceipt(.saveMixedNote(note), transfer: signal)
            }
        )
    }

    @ViewBuilder private func savedRows(_ current: CloudFavoritesCache.Snapshot) -> some View {
        let favorites = current.favorites
        let account = workspace.account
        let filter = search
        let scoped = favorites.filter(filter.matchesScope)
        let visible = favorites.filter(filter.matches)
        let filtering = filter.isFiltering
        let partialInventory = current.more || syncIncomplete
        let partialTags = filter.searchesTags && scoped.contains { $0.tags == nil }
        let partialNoteSummaries = !filter.query.isEmpty && scoped.contains { item in
            CloudFavoriteNoteBodySearch.admits(item, filter: filter) && item.noteSearch?.complete != true
        }
        let unknownDates = filter.dateRange == nil ? 0 : favorites.lazy.filter(filter.hasUnknownDate).count
        let partial = partialInventory || partialTags || partialNoteSummaries || unknownDates > 0
        let tagChoices = CloudFavorite.tagChoices(in: scoped)
        let showBodySearch = selectingBatch == nil && FavoriteContent.validText(filter.query, max: 256, empty: false) &&
            (currentNoteBodySearch != nil || scoped.contains { CloudFavoriteNoteBodySearch.admits($0, filter: filter) })
        searchOptionsRow
        if !tagChoices.labels.isEmpty || tagFilter != nil {
            Section {
                Picker("收藏标签", selection: $tagFilter) {
                    Text("全部标签").tag(nil as String?)
                    ForEach(tagChoices.labels, id: \.self) { label in
                        Text(verbatim: label).tag(Optional(label))
                    }
                    if let tagFilter, !tagChoices.labels.contains(tagFilter) {
                        Text("已选标签 · \(tagFilter)").tag(Optional(tagFilter))
                    }
                }
            } footer: {
                if tagChoices.more { Text("只列出部分标签，可用搜索框查找其他已读取的标签。") }
            }
        }
        if selectingBatch != nil {
            Section {
                Button("核对所选 \(batchSelection.count) 项") { prepareBatch() }
                    .disabled(!canWrite || !CloudFavoriteDeleteBatch.countRange.contains(batchSelection.count))
                Button("取消批量选择", role: .cancel) {
                    selectingBatch = nil
                    batchSelection.removeAll()
                }
            } footer: {
                Text("仅可从当前列表逐项选择 2 至 10 条。更改搜索或筛选条件会清空已选项。")
            }
        } else if tagIndexScope != nil {
            let canDelete = visible.lazy.filter { current.canBatchDelete(.init($0)) }.prefix(2).count == 2
            let canTag = visible.lazy.filter { current.canBatchTag(.init($0)) }.prefix(2).count == 2
            if canDelete || canTag {
                Section {
                    if canDelete {
                        batchButton(.delete, systemImage: "checkmark.circle")
                    }
                    if canTag {
                        batchButton(.addTags, systemImage: "tag")
                    }
                }
            }
        }
        if showBodySearch { noteBodySearchSection(favorites, account: account) }
        if visible.isEmpty {
            if filtering {
                ContentUnavailableView(showBodySearch ? "已同步的标题、摘要和标签中没有匹配" :
                                       partial ? "已读取的内容中没有匹配" : "没有匹配的收藏",
                                       systemImage: "magnifyingglass")
            } else {
                ContentUnavailableView(partialInventory ? "已保存的分页中暂无收藏" : "这一轮同步未返回收藏",
                                       systemImage: "bookmark")
            }
        } else {
            Section {
                ForEach(visible) { item in
                    if let mode = selectingBatch {
                        let target = CloudFavoriteDeleteBatch.Target(item)
                        let selected = batchSelection.contains(target)
                        let eligible = mode.permits(target, in: current)
                        Button {
                            if selected {
                                batchSelection.remove(target)
                            } else if canWrite, eligible,
                                      matchesCurrentFilter(item), batchSelection.count < CloudFavoriteDeleteBatch.countRange.upperBound {
                                batchSelection.insert(target)
                            }
                        } label: {
                            HStack {
                                favoriteRowLabel(item)
                                Spacer()
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .disabled(!selected && (!canWrite || !eligible ||
                                                batchSelection.count >= CloudFavoriteDeleteBatch.countRange.upperBound))
                    } else {
                        favoriteNavigationLink(item, account: account)
                    }
                }
            }
        }
        if filtering, partialInventory {
            Text("同步未完成，搜索只涵盖已保存的分页。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if filtering, partialTags {
            Text("有些标签尚未读取或无法核对，按标签搜索可能不完整。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if partialNoteSummaries {
            Text("部分笔记摘要未补全或有截断，摘要搜索可能不完整。可补全摘要，或单独搜索笔记正文。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if unknownDates > 0 {
            Text("\(unknownDates) 项没有可用的收藏日期，未纳入日期筛选。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func favoriteNavigationLink(_ item: CloudFavorite, account: String) -> some View {
        NavigationLink {
            CloudFavoriteDetail(workspace: workspace, inbox: inbox, item: item,
                                locationChoices: { syncedLocations(for: account) },
                                reviewLocation: { reference, generation in
                                    try await reviewedLocation(reference, account: account, generation: generation)
                                }, permitsWrite: { canWrite },
                                permitsNoteEdit: { id, sequence in
                                    currentSnapshot?.canEditNote(id: id, sequence: sequence) == true
                                }, submit: submit,
                                submitAssets: { edit, signal in
                                    try await submit(.editNoteAssets(edit), transfer: signal)
                                })
        } label: { favoriteRowLabel(item) }
    }

    private func noteBodySearchSection(_ favorites: [CloudFavorite], account: String) -> some View {
        let result = currentNoteBodySearch?.result
        return Section {
            if readingNoteBodies, result != nil {
                ProgressView(stoppingNoteBodySearch ? "正在停止正文搜索…" : "正在核对笔记正文…")
                Button("停止正文搜索", role: .cancel) {
                    stoppingNoteBodySearch = true
                    running?.cancel()
                }
                .disabled(stoppingNoteBodySearch)
            } else if result == nil || result?.next != nil {
                Button {
                    startNoteBodySearch()
                } label: {
                    Label(result == nil ? "搜索微信笔记正文" : "继续搜索笔记正文", systemImage: "text.magnifyingglass")
                }
                .disabled(!canSearchNoteBodies)
            }
            if let result {
                Text("已核对正文 \(result.total - result.unread) / \(result.total) 条")
                    .font(.footnote).foregroundStyle(.secondary)
                if result.unread > 0 {
                    Text("\(result.unread) 条正文尚未核对，可能尚未读取、版本已变化，或格式暂不支持。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if result.next == nil && !readingNoteBodies && result.matched.isEmpty {
                    Text(result.unread > 0 ? "已核对的正文中没有匹配" : "正文中没有额外匹配")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if result.next == nil && !readingNoteBodies && result.unread > 0 {
                    Button("清除结果以重新搜索", action: clearNoteBodySearch)
                }
                ForEach(favorites.filter(result.matches)) { item in
                    favoriteNavigationLink(item, account: account)
                }
            }
        } header: {
            Text("微信笔记正文")
        } footer: {
            Text("每次最多核对 \(NoteBodySearchRun.batchLimit) 条已同步且符合筛选的笔记。关键词只在本机匹配可读正文；不下载附件，不保存正文或匹配记录。")
        }
        .privacySensitive()
    }

    private func favoriteRowLabel(_ item: CloudFavorite) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 5) {
                if item.title.isEmpty {
                    Text(verbatim: item.typeTitle)
                } else {
                    Text(verbatim: item.title).lineLimit(1)
                }
                if !item.preview.isEmpty {
                    Text(verbatim: item.preview).foregroundStyle(.secondary).font(.footnote).lineLimit(2)
                }
                if let tags = item.tags, !tags.isEmpty {
                    Text(verbatim: tags.joined(separator: " · "))
                        .foregroundStyle(.secondary).font(.caption).lineLimit(1)
                }
            }
        } icon: { Image(systemName: item.kind?.symbol ?? "bookmark") }
    }

    private func matchesCurrentFilter(_ item: CloudFavorite) -> Bool {
        search.matches(item)
    }

    private func batchButton(_ mode: CloudFavoriteBatchMode, systemImage: String) -> some View {
        Button {
            guard canWrite else { return }
            batchSelection.removeAll()
            selectingBatch = mode
        } label: {
            Label(mode.title, systemImage: systemImage)
        }
        .disabled(!canWrite)
    }

    private func batchRows(_ targets: [CloudFavoriteDeleteBatch.Target], account: String,
                           mode: CloudFavoriteBatchMode) -> [CloudFavoriteBatchRow]? {
        guard let snapshot = currentSnapshot, snapshot.account == account,
              workspace.account == account, snapshot.updated != nil else { return nil }
        var rows: [CloudFavoriteBatchRow] = []
        for target in targets {
            guard mode.permits(target, in: snapshot), let item = snapshot.records[target.id],
                  matchesCurrentFilter(item) else { return nil }
            rows.append(.init(target: target, title: item.title.isEmpty
                              ? (item.preview.isEmpty ? item.typeTitle : item.preview) : item.title))
        }
        return rows
    }

    private func prepareBatch() {
        let targets = batchSelection.sorted { $0.id < $1.id }
        guard let mode = selectingBatch, canWrite, let scope = tagIndexScope,
              CloudFavoriteDeleteBatch.valid(targets),
              let rows = batchRows(targets, account: scope.account, mode: mode) else {
            batchSelection.removeAll()
            batchSelectionChanged = true
            return
        }
        batchReview = .init(scope: scope, mode: mode, targets: targets, rows: rows, search: search)
    }

    private func isCurrentBatchScope(_ review: BatchReview) -> Bool {
        batchReview?.id == review.id && tagIndexScope == review.scope && search == review.search
    }

    private func submitBatch(_ review: BatchReview, tags: [String]) async throws -> CloudFavoriteReceipt {
        let notSubmitted = CloudFavoriteReceipt(outcome: .notSubmitted, id: nil)
        guard !Task.isCancelled, canWrite, isCurrentBatchScope(review), selectingBatch == review.mode,
              batchSelection == Set(review.targets),
              batchRows(review.targets, account: review.scope.account, mode: review.mode) == review.rows else { return notSubmitted }
        let command: CloudFavoriteCommand
        switch review.mode {
        case .delete:
            guard tags.isEmpty, let batch = CloudFavoriteDeleteBatch(account: review.scope.account, targets: review.targets)
            else { return notSubmitted }
            command = .deleteBatch(batch)
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
        case .addTags:
            guard let batch = CloudFavoriteTagBatch(account: review.scope.account, targets: review.targets, tags: tags),
                  tags.count == batch.tags.count,
                  zip(tags, batch.tags).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) })
            else { return notSubmitted }
            command = .addTagsBatch(batch)
        }
        selectingBatch = nil
        batchSelection.removeAll()
        do {
            let receipt = try await workspace.writeCloudFavoriteReceipt(command, in: inbox)
            if isCurrentBatchScope(review) {
                recoverCache()
                if review.mode == .delete {
                    if receipt.outcome == .needsReview, let pending = currentSnapshot?.pending,
                       pending.deleteTargets == review.targets, pending.batchDeleteAcknowledgedIDs != nil {
                        refreshAfterWrite()
                    }
                } else {
                    let affected = Set((receipt.tagResults ?? []).lazy.filter {
                        $0.status == .confirmed || $0.status == .unchanged
                    }.map(\.id))
                    if receipt.outcome == .accepted || !affected.isEmpty { refreshAfterWrite(affectedTagIDs: affected) }
                }
            }
            return receipt
        } catch {
            if isCurrentBatchScope(review) { recoverCache() }
            throw error
        }
    }

    private func cancelBatch() {
        selectingBatch = nil
        batchSelection.removeAll()
        batchReview = nil
        batchSelectionChanged = false
    }

    private func submit(_ command: CloudFavoriteCommand) async throws -> CloudFavoriteOutcome {
        try await submit(command, transfer: nil)
    }

    private func submit(_ command: CloudFavoriteCommand,
                        transfer: FileTransferSignal?) async throws -> CloudFavoriteOutcome {
        try await submitReceipt(command, transfer: transfer).outcome
    }

    private func submitReceipt(_ command: CloudFavoriteCommand,
                               transfer: FileTransferSignal? = nil) async throws -> CloudFavoriteReceipt {
        guard canWrite, let scope = tagIndexScope else { return .init(outcome: .notSubmitted, id: nil) }
        let requestedDelete: CloudFavoriteDeleteBatch.Target?
        if case .delete(let id, let sequence) = command {
            requestedDelete = .init(id: id, sequence: sequence)
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
        } else {
            requestedDelete = nil
        }
        let result = try await workspace.writeCloudFavoriteReceipt(command, in: inbox, transfer: transfer)
        if tagIndexScope == scope {
            recoverCache()
            if result.outcome == .accepted {
                refreshAfterWrite()
            } else if result.outcome == .needsReview, let requestedDelete,
                      let pending = currentSnapshot?.pending,
                      pending.singleDeleteTarget == requestedDelete, pending.deleteAcknowledged == true {
                refreshAfterWrite()
            }
        }
        return result
    }

    private func recoverCache() {
        guard let account = cacheAccount else { return }
        clearNoteBodySearch()
        do { snapshot = try CloudFavoritesCache(account: account).load(); failure = nil }
        catch { snapshot = nil; failure = .cache }
    }

    private func clearNoteBodySearch() {
        if readingNoteBodies {
            stoppingNoteBodySearch = true
            running?.cancel()
        }
        noteBodySearch = nil
    }

    private func startNoteBodySearch() {
        guard canSearchNoteBodies, let scope = tagIndexScope, let snapshot = currentSnapshot else { return }
        let filter = search
        guard let initial = currentNoteBodySearch?.result ?? .init(filter: filter, favorites: snapshot.favorites)
        else { return }
        noteBodySearch = .init(scope: scope, result: initial)
        guard initial.next != nil else { return }
        readingNoteBodies = true
        stoppingNoteBodySearch = false
        running = Task { @MainActor in
            defer {
                readingNoteBodies = false
                stoppingNoteBodySearch = false
                running = nil
            }
            for _ in 0..<NoteBodySearchRun.batchLimit {
                guard !Task.isCancelled, !workspace.cloudFavoritesWriting,
                      let run = currentNoteBodySearch, run.scope == scope, run.result.filter == filter,
                      let target = run.result.next else { return }
                guard let row = currentSnapshot?.records[target.id], !row.deleted, row.type == 18,
                      row.sequence == target.sequence else { return }
                let body = try? await workspace.readCloudFavoriteNoteBody(target.id, sequence: target.sequence,
                                                                          generation: scope.generation, in: inbox)
                // Cancellation never consumes this version. A failed read in
                // the same scope advances as unread, not as a negative match.
                guard !Task.isCancelled, !workspace.cloudFavoritesWriting,
                      let current = currentNoteBodySearch, current.scope == scope, current.result.filter == filter,
                      let latest = currentSnapshot?.records[target.id], !latest.deleted, latest.type == 18,
                      latest.sequence == target.sequence else { return }
                guard noteBodySearch?.result.record(target, body: body) == true else { return }
                await Task.yield()
            }
        }
    }

    private func cancelAcknowledgedLookup() {
        acknowledgedLookup?.cancel()
        acknowledgedLookup = nil
        acknowledgedLookupToken = nil
        acknowledgedLookupResult = nil
    }

    private func lookupAcknowledgedSave(_ target: AcknowledgedLookupTarget) {
        guard acknowledgedLookupTarget == target, acknowledgedLookup == nil, running == nil,
              !workspace.cloudFavoritesWriting else { return }
        let activeCache = CloudFavoritesCache(account: target.scope.account)
        guard (try? activeCache.load().pending) == target.review else { return }
        let token = UUID()
        acknowledgedLookupToken = token
        acknowledgedLookupResult = nil
        acknowledgedLookup = Task { @MainActor in
            defer {
                if acknowledgedLookupToken == token {
                    acknowledgedLookup = nil
                    acknowledgedLookupToken = nil
                }
            }
            guard !Task.isCancelled, acknowledgedLookupToken == token, acknowledgedLookupTarget == target,
                  (try? activeCache.load().pending) == target.review else { return }
            let record = try? await workspace.readCloudFavorite(target.id, in: inbox)
            guard !Task.isCancelled, acknowledgedLookupToken == token, acknowledgedLookupTarget == target,
                  (try? activeCache.load().pending) == target.review else { return }
            // A detail lookup by ID cannot establish that the reviewed
            // upload's contents match. Never resolve its pending journal here.
            acknowledgedLookupResult = .init(target: target, deleted: record?.id == target.id ? record?.deleted : nil)
        }
    }

    private func startTagIndex(only ids: Set<UInt32>? = nil) {
        guard let scope = tagIndexScope, running == nil, acknowledgedLookup == nil, !workspace.cloudFavoritesWriting,
              let initial = currentSnapshot, initial.missingMetadataIndexCount > 0,
              failure != .cache, failure != .full else { return }
        let available = initial.metadataIndexTargets(only: ids)
        if ids == nil { deferredTagTargets.formIntersection(Set(available)) }
        let fresh = available.filter { !deferredTagTargets.contains($0) }
        // A later explicit tap may retry unresolved versions, but a pass
        // never rereads them itself or lets them starve untouched rows.
        let planned: [CloudFavoriteTagIndex.Target]
        if fresh.isEmpty {
            guard ids == nil, !available.isEmpty else { return }
            deferredTagTargets.subtract(available)
            planned = available
        } else {
            planned = fresh
        }
        let activeCache = CloudFavoritesCache(account: scope.account)
        clearNoteBodySearch()
        failure = nil
        metadataWasStopped = false
        metadataProgress = .init(scope: scope, total: planned.count)
        running = Task { @MainActor in
            defer { metadataProgress = nil; running = nil }
            var before = initial
            let width = CloudFavoriteTagIndex.batchLimit
            do {
                for offset in stride(from: 0, to: planned.count, by: width) {
                    if offset > 0 { try await Task.sleep(for: .milliseconds(180)) }
                    guard !Task.isCancelled, tagIndexScope == scope, !workspace.cloudFavoritesWriting else { return }
                    let targets = Array(planned[offset..<min(planned.count, offset + width)])
                    guard targets.allSatisfy(before.needsMetadataIndex) else { throw CloudFavoritesCache.Issue.changed }
                    let index = try await workspace.readCloudFavoriteTagIndex(targets, generation: scope.generation, in: inbox)
                    guard !Task.isCancelled, tagIndexScope == scope, !workspace.cloudFavoritesWriting else { return }
                    before = try activeCache.applyTagIndex(index, targets: targets, against: before)
                    snapshot = before
                    metadataProgress?.processed += targets.count
                    deferredTagTargets.formUnion(targets.filter(before.needsMetadataIndex))
                }
            } catch {
                guard !Task.isCancelled, tagIndexScope == scope else { return }
                switch error {
                case CloudFavoritesCache.Issue.full: failure = .full
                case CloudFavoritesCache.Issue.changed:
                    recoverCache()
                    if failure == nil { failure = .tagIndex }
                default: failure = .tagIndex
                }
            }
        }
    }

    private func stopTagIndex() {
        guard let progress = currentMetadataProgress, !progress.stopping, let running else { return }
        metadataProgress?.stopping = true
        metadataWasStopped = true
        running.cancel()
    }

    private func startManualSync() {
        startSync(limit: nil, affectedTagIDs: nil)
    }

    private func refreshAfterWrite(affectedTagIDs: Set<UInt32>? = nil) {
        startSync(limit: 8, affectedTagIDs: affectedTagIDs)
    }

    private func stopSync() {
        guard let progress = currentSyncProgress, !progress.stopping, let running else { return }
        syncProgress?.stopping = true
        syncWasStopped = true
        // The shared Rust session finishes the current read. Keep the task
        // reserved until it returns; its reply cannot advance the checkpoint.
        running.cancel()
    }

    private func startSync(limit: Int?, affectedTagIDs: Set<UInt32>?) {
        guard let scope = tagIndexScope, running == nil, acknowledgedLookup == nil, !workspace.cloudFavoritesWriting,
              currentSnapshot != nil, failure != .cache, failure != .full else { return }
        clearNoteBodySearch()
        let activeCache = CloudFavoritesCache(account: scope.account)
        let initial: CloudFavoritesCache.Snapshot
        do { initial = try activeCache.load() }
        catch { snapshot = nil; failure = .cache; return }
        snapshot = initial
        failure = nil
        syncIncomplete = true
        syncWasStopped = false
        syncProgress = .init(scope: scope)
        running = Task { @MainActor in
            var readSucceeded = false
            defer {
                syncProgress = nil
                running = nil
                if readSucceeded, !Task.isCancelled, let affectedTagIDs, !affectedTagIDs.isEmpty,
                   tagIndexScope == scope {
                    startTagIndex(only: affectedTagIDs)
                }
            }
            var before = initial
            var savedPages = 0
            do {
                while limit.map({ savedPages < $0 }) ?? true {
                    guard !Task.isCancelled, tagIndexScope == scope, !workspace.cloudFavoritesWriting else { return }
                    let page = try await workspace.readCloudFavorites(cursor: before.key, account: scope.account,
                                                                      generation: scope.generation, lease: scope.lease,
                                                                      in: inbox)
                    guard !Task.isCancelled, tagIndexScope == scope, !workspace.cloudFavoritesWriting else { return }
                    let pendingDelete = before.pending?.singleDeleteTarget
                    let pendingBatchDelete = before.pending?.batchDeleteSyncTargets
                    before = try activeCache.apply(page, against: before)
                    if let pendingDelete, before.pending == nil {
                        lastSyncedDelete = pendingDelete
                    } else if let pendingBatchDelete, before.pending == nil {
                        lastSyncedBatchDeletes = pendingBatchDelete
                    }
                    snapshot = before
                    savedPages += 1
                    syncProgress?.savedPages = savedPages
                    if !before.more {
                        syncIncomplete = false
                        readSucceeded = true
                        return
                    }
                    await Task.yield()
                }
                readSucceeded = true
            } catch {
                guard !Task.isCancelled, tagIndexScope == scope else { return }
                switch error {
                case CloudFavoritesCache.Issue.full: failure = .full
                case CloudFavoritesCache.Issue.cursorLoop: failure = .cursorLoop
                case CloudFavoritesCache.Issue.continuationLimit: failure = .continuationLimit
                case CloudFavoritesCache.Issue.changed:
                    recoverCache()
                    if failure == nil { failure = .sync }
                default: failure = .sync
                }
            }
        }
    }

    private struct SearchOptionsSheet: View {
        @Environment(\.dismiss) private var dismiss
        let request: SearchOptionsRequest
        let apply: (SearchOptions) -> Void
        @State private var options: SearchOptions

        init(request: SearchOptionsRequest, apply: @escaping (SearchOptions) -> Void) {
            self.request = request
            self.apply = apply
            _options = State(initialValue: request.initial)
        }

        var body: some View {
            NavigationStack {
                Form {
                    if !request.types.isEmpty {
                        Section {
                            ForEach(request.types) { type in
                                let selected = !options.types.isDisjoint(with: type.rawTypes)
                                Button {
                                    if selected {
                                        options.types.subtract(type.rawTypes)
                                    } else if options.typeCount < SearchType.limit {
                                        options.types.formUnion(type.rawTypes)
                                    }
                                } label: {
                                    HStack {
                                        Text(verbatim: type.name).foregroundStyle(.primary)
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark").accessibilityHidden(true)
                                        }
                                    }
                                }
                                .disabled(!selected && options.typeCount >= SearchType.limit)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        } header: {
                            Text("收藏类型")
                        } footer: {
                            Text(request.hasMoreTypes
                                 ? "可多选，命中任一已选类型即可。不选即显示全部；当前仅列出部分类型。"
                                 : "可多选，命中任一已选类型即可。不选即显示全部类型。")
                        }
                    }
                    Section {
                        dateEndpoint("使用起始日期", title: "起始日期", key: \.startDay, other: \.endDay)
                        dateEndpoint("使用截止日期", title: "截止日期", key: \.endDay, other: \.startDay)
                        if !options.valid {
                            Text("请选择有效日期，且起始日不得晚于截止日。").foregroundStyle(.red)
                        }
                    } header: {
                        Text("收藏日期")
                    } footer: {
                        Text("起始日、截止日可独立设置，包含所选那一天。优先使用创建日期；微信未提供时，使用已核实的更新日期。")
                    }
                    Section {
                        Button("清除类型和日期筛选") {
                            options = .init(calendar: options.calendar)
                        }
                        .disabled(options.types.isEmpty && options.startDay == nil && options.endDay == nil)
                    }
                }
                .environment(\.calendar, options.calendar)
                .environment(\.timeZone, options.calendar.timeZone)
                .navigationTitle("筛选收藏")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("应用") { apply(options); dismiss() }.disabled(!options.valid)
                    }
                }
            }
        }

        @ViewBuilder private func dateEndpoint(_ toggle: LocalizedStringKey, title: LocalizedStringKey,
                                               key: WritableKeyPath<SearchOptions, Date?>,
                                               other: KeyPath<SearchOptions, Date?>) -> some View {
            Toggle(toggle, isOn: Binding(
                get: { options[keyPath: key] != nil },
                set: { enabled in
                    options[keyPath: key] = enabled ? options.calendar.startOfDay(for: options[keyPath: other] ?? .now) : nil
                }
            ))
            if options[keyPath: key] != nil {
                DatePicker(title, selection: Binding(
                    get: { options[keyPath: key] ?? .now },
                    set: { options[keyPath: key] = options.calendar.startOfDay(for: $0) }
                ), displayedComponents: .date)
            }
        }
    }
}

private enum CloudFavoriteBatchMode: Equatable {
    case delete, addTags

    var title: LocalizedStringKey {
        switch self {
        case .delete: "批量删除微信收藏"
        case .addTags: "批量添加微信收藏标签"
        }
    }

    func permits(_ target: CloudFavoriteDeleteBatch.Target, in snapshot: CloudFavoritesCache.Snapshot) -> Bool {
        switch self {
        case .delete: snapshot.canBatchDelete(target)
        case .addTags: snapshot.canBatchTag(target)
        }
    }
}

private struct CloudFavoriteBatchRow: Identifiable, Equatable {
    let target: CloudFavoriteDeleteBatch.Target
    let title: String
    var id: UInt32 { target.id }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.target == rhs.target && lhs.title.utf8.elementsEqual(rhs.title.utf8)
    }
}

@MainActor
private struct CloudFavoriteBatchSheet: View {
    let mode: CloudFavoriteBatchMode
    let account: String
    let rows: [CloudFavoriteBatchRow]
    let current: @MainActor () -> Bool
    let synchronizedDeletes: @MainActor () -> Set<UInt32>
    let submit: @MainActor ([String]) async throws -> CloudFavoriteReceipt
    @Environment(\.dismiss) private var dismiss
    @State private var task: Task<Void, Never>?
    @State private var receipt: CloudFavoriteReceipt?
    @State private var failure: LocalizedStringKey?
    @State private var rawTags = ""
    @State private var reviewedTags: [String]?

    private var proposedTags: [String]? {
        guard rawTags.utf8.count <= 4096 else { return nil }
        return CloudFavoriteTagBatch.normalizedTags(rawTags.components(separatedBy: CharacterSet(charactersIn: ",，")))
    }

    private var primaryTitle: LocalizedStringKey {
        switch mode {
        case .delete: "确认从微信删除"
        case .addTags: reviewedTags == nil ? "核对标签" : "确认添加标签"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("微信账号") { Text(verbatim: account) }
                } footer: {
                    if mode == .delete {
                        Text("将从此账号的微信云端收藏删除所选项目，不会改变本机收藏。")
                    } else {
                        Text("只向此账号的微信云端收藏追加标签，原有标签保留。微信逐项处理，可能只完成一部分，不会改变本机收藏。")
                    }
                }
                Section("所选 \(rows.count) 项") {
                    ForEach(rows) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.title)
                            if mode == .delete, let receipt {
                                deleteStatus(item.id, receipt: receipt)
                            }
                            if let result = receipt?.tagResults?.first(where: { $0.id == item.id }) {
                                tagStatus(result.status)
                            }
                        }
                    }
                }
                if mode == .addTags { tagInputSection }
                if task != nil {
                    if mode == .delete { ProgressView("正在请求微信删除…") }
                    else { ProgressView("正在逐项向微信添加标签…") }
                }
                if let receipt { receiptStatus(receipt) }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(receipt == nil && failure == nil ? "取消" : "关闭") { dismiss() }
                        .disabled(task != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(primaryTitle, role: mode == .delete ? .destructive : nil, action: reviewOrPerform)
                        .foregroundStyle(mode == .delete ? Color.red : .accentColor)
                        .disabled(task != nil || receipt != nil || failure != nil || !current() ||
                                  (mode == .addTags && reviewedTags == nil && proposedTags == nil))
                }
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .privacySensitive()
    }

    @ViewBuilder private var tagInputSection: some View {
        if let reviewedTags {
            Section("将追加这些标签") {
                ForEach(Array(reviewedTags.enumerated()), id: \.offset) { _, label in Text(verbatim: label) }
                if task == nil, receipt == nil, failure == nil {
                    Button("返回修改标签") { self.reviewedTags = nil }
                }
            }
        } else {
            Section {
                TextField("输入要添加的标签", text: $rawTags, axis: .vertical)
                    .lineLimit(2...4)
                if !rawTags.isEmpty && proposedTags == nil {
                    Label("请检查标签数量、长度和字符。", systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("用逗号分隔 1 至 12 个标签；每个最多 80 个 UTF-8 字节。重复标签会合并，提交前可核对最终内容。")
            }
        }
    }

    private func tagStatus(_ status: CloudFavoriteTagBatch.TagResult.Status) -> some View {
        let label: LocalizedStringKey
        let symbol: String
        switch status {
        case .confirmed: label = "微信确认添加"; symbol = "checkmark.circle"
        case .unchanged: label = "标签原已存在，未改动"; symbol = "equal.circle"
        case .rejected: label = "微信拒绝"; symbol = "xmark.circle"
        case .notSubmitted: label = "未提交"; symbol = "minus.circle"
        case .needsReview: label = "结果待确认"; symbol = "questionmark.circle"
        }
        return Label(label, systemImage: symbol).font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func deleteStatus(_ id: UInt32, receipt: CloudFavoriteReceipt) -> some View {
        let result = receipt.deleteResults?.first { $0.id == id }
        if result?.deleted == false {
            Label("微信拒绝了该项请求", systemImage: "xmark.circle").font(.footnote).foregroundStyle(.secondary)
        } else if (receipt.outcome == .accepted || receipt.outcome == .needsReview), synchronizedDeletes().contains(id) {
            Label("已同步确认删除", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.secondary)
        } else if result?.deleted == true {
            Label("微信已接受，待同步核对", systemImage: "clock").font(.footnote).foregroundStyle(.secondary)
        } else if receipt.outcome == .needsReview {
            Label("未取得逐项回执", systemImage: "questionmark.circle").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func receiptStatus(_ receipt: CloudFavoriteReceipt) -> some View {
        switch receipt.outcome {
        case .accepted:
            if mode == .delete {
                batchDeleteReceiptStatus(receipt)
            } else {
                let confirmed = receipt.tagResults?.lazy.filter { $0.status == .confirmed }.count ?? 0
                Text("微信确认添加标签 \(confirmed) 项；其余项目的结果见上方。标签会按正常同步和索引结果更新。")
            }
        case .rejected:
            if mode == .delete { Text("微信拒绝了这次批量删除。") }
            else { Text("微信拒绝了这次批量添加标签。") }
        case .notSubmitted:
            Text("未提交。请同步后确认所选收藏和连接状态，再重新选择。")
        case .needsReview:
            if mode == .delete { batchDeleteReceiptStatus(receipt) }
            else { Text("部分或全部标签结果待确认。请在官方微信核对，不要重复添加。") }
        }
    }

    @ViewBuilder private func batchDeleteReceiptStatus(_ receipt: CloudFavoriteReceipt) -> some View {
        let accepted = receipt.deleteResults.map { Set($0.lazy.filter(\.deleted).map(\.id)) }
        let targets = accepted ?? Set(rows.map(\.id))
        let confirmed = synchronizedDeletes().intersection(targets).count
        if targets.isEmpty {
            Text("微信明确拒绝了全部 \(rows.count) 项删除请求。")
        } else if confirmed == targets.count {
            Text("已通过同步确认 \(confirmed) 项收藏删除。其余项目的回执见上方。")
        } else {
            Text("已同步确认 \(confirmed) / \(targets.count) 项。可返回「收藏」继续同步核对，不要重复删除。")
        }
    }

    private func reviewOrPerform() {
        guard task == nil, receipt == nil, failure == nil, current() else { return }
        if mode == .addTags, reviewedTags == nil {
            reviewedTags = proposedTags
            return
        }
        let tags = reviewedTags ?? []
        task = Task {
            defer { task = nil }
            guard !Task.isCancelled, current() else { return }
            do {
                let result = try await submit(tags)
                if !Task.isCancelled, current() { receipt = result }
            } catch CloudFavoritesCache.Issue.pendingWrite {
                if !Task.isCancelled, current() { failure = "未提交：有上次写入待确认，请先在「微信收藏」核对。" }
            } catch {
                if !Task.isCancelled, current() { failure = "未提交：所选收藏已变化，或无法保存本次操作状态。" }
            }
        }
    }
}

@MainActor
private struct CloudFavoriteDetail: View {
    let workspace: NativeWorkspace
    let inbox: DemoStore
    let item: CloudFavorite
    let locationChoices: () -> [CloudFavorite]
    let reviewLocation: (CloudFavoriteLocationReference, UInt64) async throws -> CloudFavoriteLocationCopy
    let permitsWrite: () -> Bool
    let permitsNoteEdit: (UInt32, UInt32) -> Bool
    let submit: (CloudFavoriteCommand) async throws -> CloudFavoriteOutcome
    let submitAssets: (CloudFavoriteNoteAssetEdit, FileTransferSignal) async throws -> CloudFavoriteOutcome
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var reviewedURL: URL?
    @State private var showingURL = false
    @State private var noteLinkReview: NoteLinkReview?
    @State private var record: CloudFavoriteRecord?
    @State private var failed = false
    @State private var editingTags = false
    @State private var editingText = false
    @State private var editingLink = false
    @State private var confirmDelete = false
    @State private var message: CloudFavoriteOutcome?
    @State private var submitting = false
    @State private var chatRecordTask: Task<Void, Never>?
    @State private var chatRecordRequest: UUID?
    @State private var chatRecordFailed = false
    @State private var loadedChatRecord: LoadedChatRecord?
    @State private var noteReadTask: Task<Void, Never>?
    @State private var noteReadID: UUID?
    @State private var noteFailed = false
    @State private var loadedNote: LoadedNote?
    @State private var noteMediaTask: Task<Void, Never>?
    @State private var noteMediaSignal: FileTransferSignal?
    @State private var noteMediaID: UUID?
    @State private var noteMediaFailed = false
    @State private var noteMediaPreview: NoteMediaPreview?
    @State private var noteInlinePreview: NoteInlinePreview?
    @State private var standaloneMediaPreview: StandaloneMediaPreview?
    @State private var noteEditSession: NoteEditSession?
    @State private var noteEditRefresh: Task<Void, Never>?
    @State private var versionedReadback: VersionedReadback?

    private struct ChatRecordTarget: Equatable {
        let account: String
        let id: UInt32
        let sequence: UInt32
        let revision: String
        let generation: UInt64
        let lease: UUID
    }

    private struct LoadedChatRecord: Identifiable {
        let id: UUID
        let target: ChatRecordTarget
        let transcript: CloudFavoriteChatRecord
    }

    private struct NoteTarget: Equatable {
        let account: String
        let id: UInt32
        let sequence: UInt32
        let generation: UInt64
        let lease: UUID

        func sameSubject(as other: Self) -> Bool {
            account == other.account && id == other.id && generation == other.generation && lease == other.lease
        }
    }

    private struct VersionedReadback {
        let prior: NoteTarget
        var awaitingBody = true
    }

    private struct NoteLinkReview: Identifiable {
        let id = UUID()
        let target: NoteTarget
        let block: Int
        let run: Int
        let source: CloudFavoriteNoteBody.LinkRun
        let url: URL
    }

    private struct LoadedNote {
        let target: NoteTarget
        let body: CloudFavoriteNoteBody
    }

    private struct NoteEditSession: Identifiable {
        enum Mode { case text, assets, todos, links, linkStructure, paragraphs, blocks }
        let id = UUID()
        let mode: Mode
        let target: NoteTarget
        let title: String
        let accountName: String
        let body: CloudFavoriteNoteBody
    }

    private struct NoteMediaPreview: Identifiable {
        let id: UUID
        let target: NoteTarget
        let receipt: CloudFavoriteNoteMedia
        let staging: AttachmentStaging
        let image: UIImage?
        let asset: AVURLAsset?
    }

    private struct NoteInlinePreview: Identifiable {
        let id: UUID
        let target: NoteTarget
        let index: UInt8
        let revision: String
        let metadata: CloudFavoriteNoteBody.Attachment
        let receipt: CloudFavoriteNoteMedia
        let staging: AttachmentStaging
        let wav: Data?
    }

    private struct StandaloneMediaTarget: Equatable {
        let account: String
        let id: UInt32
        let sequence: UInt32
        let generation: UInt64
        let lease: UUID
        let original: CloudFavoriteStandaloneOriginal
    }

    private struct StandaloneMediaPreview: Identifiable {
        let id: UUID
        let target: StandaloneMediaTarget
        let receipt: CloudFavoriteNoteMedia
        let staging: AttachmentStaging
        let content: CloudFavoritePreparedOriginal
    }

    private var active: Bool { scene == .active && workspace.displayedFavoritesInbox === inbox }
    private var canRead: Bool { active && workspace.phase == .connected }
    private var chatRecordTarget: ChatRecordTarget? {
        guard canRead, !submitting, let record, record.id == item.id, workspace.receptionGeneration > 0,
              let revision = record.openableChatRecord(type: item.type) else { return nil }
        return .init(account: workspace.account, id: record.id, sequence: record.sequence, revision: revision,
                     generation: workspace.receptionGeneration, lease: workspace.lease)
    }
    private var noteTarget: NoteTarget? {
        guard canRead, item.type == 18, let record, record.id == item.id, !record.deleted,
              record.sequence > 0, record.rich.noteDocument, workspace.receptionGeneration != 0 else { return nil }
        let target = NoteTarget(account: workspace.account, id: record.id, sequence: record.sequence,
                                generation: workspace.receptionGeneration, lease: workspace.lease)
        if let prior = versionedReadback?.prior, target.sameSubject(as: prior), target.sequence <= prior.sequence { return nil }
        return target
    }
    private var visibleNote: CloudFavoriteNoteBody? {
        guard let loadedNote, noteTarget == loadedNote.target else { return nil }
        return loadedNote.body
    }
    private var standaloneMediaTarget: StandaloneMediaTarget? {
        guard canRead, !submitting, let record, record.id == item.id, workspace.receptionGeneration > 0,
              let original = record.openableStandaloneOriginal(type: item.type) else { return nil }
        return .init(account: workspace.account, id: record.id, sequence: record.sequence,
                     generation: workspace.receptionGeneration, lease: workspace.lease, original: original)
    }
    private var canEdit: Bool {
        canRead && permitsWrite() && record?.deleted == false && (record?.sequence ?? 0) > 0 && !submitting
    }

    var body: some View {
        Group {
            if active { detailList }
            else { ContentUnavailableView("微信收藏暂不可用", systemImage: "lock") }
        }
        .navigationTitle(item.typeTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: canRead) { await refresh() }
        .onChange(of: canRead) { _, allowed in
            if !allowed {
                noteEditRefresh?.cancel(); noteEditRefresh = nil; versionedReadback = nil
                showingURL = false; reviewedURL = nil; record = nil; clearNoteRead(); clearChatRecord()
            }
        }
        .onChange(of: chatRecordTarget) { _, _ in clearChatRecord() }
        .onChange(of: noteTarget) { _, new in
            clearNoteRead()
            guard let new, let readback = versionedReadback else { return }
            guard new.sameSubject(as: readback.prior) else { versionedReadback = nil; return }
            if readback.awaitingBody && new.sequence > readback.prior.sequence {
                versionedReadback?.awaitingBody = false
                startNoteRead()
            }
        }
        .onChange(of: standaloneMediaTarget) { _, _ in clearNoteMedia() }
        .onDisappear {
            noteEditRefresh?.cancel(); noteEditRefresh = nil; versionedReadback = nil
            clearNoteRead()
            clearChatRecord()
        }
        .sheet(item: $loadedChatRecord) { selection in
            if canShowChatRecord(selection) {
                CloudFavoriteChatRecordSheet(transcript: selection.transcript,
                                             current: { canShowChatRecord(selection) }) { entry, staging, signal in
                    guard canShowChatRecord(selection) else { throw NativeIssue.unavailable }
                    let receipt = try await workspace.readCloudFavoriteChatRecordOriginal(
                        selection.transcript, entry: entry, generation: selection.target.generation,
                        into: staging, signal: signal, in: inbox)
                    guard !Task.isCancelled, canShowChatRecord(selection) else { throw NativeIssue.unavailable }
                    return receipt
                }
            }
        }
        .sheet(item: $noteEditSession) { session in
            if canShowNoteEditor(session) {
                switch session.mode {
                case .text:
                    CloudFavoriteNoteTextEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) }) { edit in
                            try await applyNoteEdit(edit, to: session)
                        }
                case .assets:
                    CloudFavoriteNoteAssetEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) },
                        locationChoices: { canShowNoteEditor(session) ? locationChoices() : [] },
                        reviewLocation: { reference in
                            guard !Task.isCancelled, canApplyNoteEdit(session) else { throw NativeIssue.unavailable }
                            let copy = try await reviewLocation(reference, session.target.generation)
                            guard !Task.isCancelled, canApplyNoteEdit(session), copy.account == session.target.account,
                                  copy.reference == reference else { throw NativeIssue.unavailable }
                            return copy
                        }) { edit, signal in
                            try await applyNoteAssets(edit, signal: signal, to: session)
                        }
                case .todos:
                    CloudFavoriteNoteTodoEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) }) { edit in
                            try await applyNoteTodos(edit, to: session)
                        }
                case .links:
                    CloudFavoriteNoteLinkEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) }) { edit in
                            try await applyNoteLinks(edit, to: session)
                        }
                case .linkStructure:
                    CloudFavoriteNoteLinkStructureEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) }) { edit in
                            try await applyNoteLinkStructure(edit, to: session)
                        }
                case .paragraphs, .blocks:
                    CloudFavoriteNoteParagraphEditor(account: session.target.account, accountName: session.accountName,
                        title: session.title, note: session.body, structured: session.mode == .blocks,
                        current: { canShowNoteEditor(session) },
                        permitted: { canApplyNoteEdit(session) }) { edit in
                            switch edit {
                            case .paragraphs(let value): try await applyNoteParagraphs(value, to: session)
                            case .blocks(let value): try await applyNoteBlocks(value, to: session)
                            }
                        }
                }
            }
        }
        .sheet(item: $noteMediaPreview) { preview in
            if canShowNoteMedia(preview) {
                CloudFavoriteNoteMediaViewer(kind: preview.receipt.kind, image: preview.image,
                    asset: preview.asset, retainedFile: preview.staging, standaloneBytes: nil, standaloneProfile: nil,
                    displayed: { canShowNoteMedia(preview) })
            }
        }
        .sheet(item: $standaloneMediaPreview) { preview in
            if canShowStandaloneMedia(preview) {
                switch preview.content {
                case .visual(let image, let asset):
                    CloudFavoriteNoteMediaViewer(kind: preview.receipt.kind, image: image,
                        asset: asset, retainedFile: preview.staging, standaloneBytes: preview.receipt.byteCount,
                        standaloneProfile: preview.target.original.profile,
                        displayed: { canShowStandaloneMedia(preview) })
                case .file:
                    CloudFavoriteFileExportReview(noteMetadata: nil, staging: preview.staging,
                        bytes: preview.receipt.byteCount, displayed: { canShowStandaloneMedia(preview) })
                case .voice(let wav):
                    CloudFavoriteVoicePlaybackReview(noteMetadata: nil, bytes: preview.receipt.byteCount, wav: wav,
                        displayed: { canShowStandaloneMedia(preview) })
                }
            }
        }
        .sheet(item: $noteInlinePreview) { preview in
            if canShowInlinePreview(preview) {
                if preview.receipt.kind == .file {
                    CloudFavoriteFileExportReview(noteMetadata: preview.metadata, staging: preview.staging,
                        bytes: preview.receipt.byteCount, displayed: { canShowInlinePreview(preview) })
                } else if let wav = preview.wav {
                    CloudFavoriteVoicePlaybackReview(noteMetadata: preview.metadata, bytes: preview.receipt.byteCount, wav: wav,
                        displayed: { canShowInlinePreview(preview) })
                }
            }
        }
        .sheet(isPresented: $showingURL, onDismiss: { reviewedURL = nil }) {
            if canRead, let url = reviewedURL, record?.rich.webAddress == url {
                CloudFavoriteExternalAddressReview(address: url) {
                    guard canRead, record?.rich.webAddress == url else { return }
                    showingURL = false
                    openURL(url)
                }
            }
        }
        .sheet(item: $noteLinkReview) { selection in
            if canShowNoteLink(selection) {
                CloudFavoriteExternalAddressReview(address: selection.url) {
                    guard canShowNoteLink(selection) else { noteLinkReview = nil; return }
                    noteLinkReview = nil
                    openURL(selection.url)
                }
            }
        }
        .sheet(isPresented: $editingTags) {
            if canRead, let record, let tags = record.tags {
                CloudFavoriteEditor(mode: .tags, account: workspace.accountDisplayName,
                                    initial: tags.joined(separator: "，")) { command in
                    guard case .tags(let tags) = command else { return .init(outcome: .notSubmitted, id: nil) }
                    let outcome = try await submit(.tags(id: record.id, sequence: record.sequence, values: tags))
                    if outcome == .accepted { await refresh() }
                    return .init(outcome: outcome, id: nil)
                }
            }
        }
        .sheet(isPresented: $editingText) {
            if canRead, let record, record.editableText {
                CloudFavoriteEditor(mode: .editText, account: workspace.accountDisplayName, initial: record.body) { command in
                    guard case .text(let text) = command, text != record.body else { return .init(outcome: .notSubmitted, id: nil) }
                    let outcome = try await submit(.editText(id: record.id, sequence: record.sequence, text: text))
                    if outcome == .accepted { await refresh() }
                    return .init(outcome: outcome, id: nil)
                }
            }
        }
        .sheet(isPresented: $editingLink) {
            if canRead, let record, record.editableLink, let address = record.rich.link {
                CloudFavoriteEditor(mode: .editLink, account: workspace.accountDisplayName,
                                    initial: address, initialTitle: record.title) { command in
                    guard case .link(let title, let address) = command else { return .init(outcome: .notSubmitted, id: nil) }
                    let outcome = try await submit(.editLink(id: record.id, sequence: record.sequence, title: title, address: address))
                    if outcome == .accepted { await refresh() }
                    return .init(outcome: outcome, id: nil)
                }
            }
        }
        .alert("从微信云端删除这条收藏？", isPresented: $confirmDelete, presenting: record) { selected in
            Button("删除", role: .destructive) {
                Task { @MainActor in
                    guard canEdit, selected.id == item.id, record?.sequence == selected.sequence else { return }
                    submitting = true
                    defer { submitting = false }
                    do {
                        let outcome = try await submit(.delete(id: selected.id, sequence: selected.sequence))
                        if outcome == .accepted && active { dismiss() }
                        else if active { message = outcome }
                    } catch {
                        if active { message = .notSubmitted }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("只提交当前账号选中的这一条收藏；是否已删除以微信同步结果为准。")
        }
        .alert("微信收藏", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: {
            if message == .needsReview {
                Text("删除结果待确认。可返回「收藏」同步核对，不要重复提交。")
            } else if let message { Text(message.label) }
        }
    }

    private var detailList: some View {
        List {
            if record?.deleted == true {
                ContentUnavailableView("这条微信收藏已删除", systemImage: "trash")
            } else {
                Section {
                    let title = record?.title ?? item.title
                    let body = record?.body ?? item.preview
                    if !title.isEmpty { Text(verbatim: title).font(.headline).textSelection(.enabled) }
                    if visibleNote == nil, !body.isEmpty { Text(verbatim: body).textSelection(.enabled) }
                    if item.updated > 0 {
                        LabeledContent("更新日期") {
                            Text(Date(timeIntervalSince1970: Double(item.updated)), style: .date)
                        }
                    }
                    if let favoriteDate = item.favoriteDate, favoriteDate > 0 {
                        LabeledContent("收藏日期") {
                            Text(Date(timeIntervalSince1970: Double(favoriteDate)), style: .date)
                        }
                    }
                    if body.isEmpty && record?.rich.hasContent != true {
                        Label("这项收藏暂没有可显示的摘要。", systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                    if record == nil {
                        if failed || !canRead {
                            Label("未能获取最新详情，当前只显示缓存。", systemImage: "info.circle")
                                .foregroundStyle(.secondary)
                        } else { ProgressView("正在读取云端详情…") }
                    }
                }
                if item.type == 18, record?.rich.noteDocument == true {
                    noteBodySection
                }
                if let target = chatRecordTarget {
                    chatRecordSection(target)
                }
                if visibleNote == nil, let rich = record?.rich, rich.hasContent {
                    richSections(rich)
                }
                if let target = standaloneMediaTarget {
                    standaloneMediaSection(target)
                }
                if record?.editableText == true {
                    Button("编辑微信收藏文字") { editingText = true }.disabled(!canEdit)
                }
                if record?.editableLink == true {
                    Button("编辑微信网页收藏") { editingLink = true }.disabled(!canEdit)
                }
                if let tags = record?.tags {
                    Section("标签") {
                        if !tags.isEmpty { Text(verbatim: tags.joined(separator: " · ")) }
                        Button("编辑微信收藏标签") { editingTags = true }.disabled(!canEdit)
                    }
                }
                if record != nil {
                    Button("从微信云端删除", role: .destructive) { confirmDelete = true }.disabled(!canEdit)
                }
            }
        }
        .refreshable { await refresh() }
    }

    private var noteBodySection: some View {
        Section {
            if let body = visibleNote {
                ForEach(Array(body.blocks.enumerated()), id: \.offset) { index, block in
                    switch block {
                    case .text(let text):
                        Text(verbatim: text.isEmpty ? " " : text).textSelection(.enabled)
                    case .linkedText(let runs):
                        CloudFavoriteNoteLinkedParagraph(runs: runs) { run in
                            guard runs.indices.contains(run) else { return }
                            startNoteLink(block: index, run: run, source: runs[run])
                        }
                    case .todo(let text, let checked):
                        FavoriteNoteReadOnlyTodo(text: text, checked: checked)
                    case .divider:
                        Divider().accessibilityLabel("分隔线")
                    case .location(let location):
                        CloudFavoriteNoteLocationRow(location: location)
                    case .image(let position):
                        Button { startNoteMedia(.image, position: position) } label: {
                            Label("查看图片 \(position)", systemImage: "photo")
                        }
                        .disabled(noteMediaTask != nil || noteMediaPreview != nil || noteInlinePreview != nil || !canRead)
                    case .video(let position):
                        Button { startNoteMedia(.video, position: position) } label: {
                            Label("播放视频 \(position)", systemImage: "play.rectangle")
                        }
                        .disabled(noteMediaTask != nil || noteMediaPreview != nil || noteInlinePreview != nil || !canRead)
                    case .attachment(let attachment):
                        CloudFavoriteNoteAttachmentRow(attachment: attachment)
                        if let open = body.openableAttachment(at: UInt8(index)) {
                            Button {
                                startNoteAttachment(UInt8(index))
                            } label: {
                                switch open.metadata.kind {
                                case .file: Label("准备导出文件", systemImage: "folder")
                                case .voice: Label("读取语音", systemImage: "waveform.circle")
                                case .chatVoice: Label("读取聊天语音", systemImage: "waveform.circle")
                                }
                            }
                            .disabled(noteMediaTask != nil || noteMediaPreview != nil || noteInlinePreview != nil || !canRead)
                        }
                    }
                }
                if body.admittedBlockRevision != nil {
                    if permitsNoteEdit(body.id, body.sequence) {
                        Button("编辑微信笔记正文结构") { openNoteEditor(.blocks) }
                            .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                                      noteInlinePreview != nil || noteLinkReview != nil)
                    } else {
                        Label("当前版本不能再次提交。读取更新版本后可继续编辑。", systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                    }
                }
                if body.hasStructuralBlocks {
                    if body.admittedEditableIndices != nil && permitsNoteEdit(body.id, body.sequence) {
                        editNoteTextButton
                    }
                    if body.admittedLinkRevision != nil && permitsNoteEdit(body.id, body.sequence) {
                        editNoteLinksButton
                    }
                    if body.admittedLinkStructureRevision != nil && permitsNoteEdit(body.id, body.sequence) {
                        editNoteLinkStructureButton
                    }
                    if body.admittedTodoIndices != nil {
                        if permitsNoteEdit(body.id, body.sequence) {
                            Button(body.admittedTodoTextIndices == nil ? "修改微信笔记待办状态" : "编辑微信笔记待办") {
                                openNoteEditor(.todos)
                            }
                                .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil || noteInlinePreview != nil)
                            Text(body.admittedTodoTextIndices == nil
                                 ? "仅可修改已获准的待办状态，正文和布局不变。"
                                 : "可修改允许编辑的待办文字和勾选状态；其他内容及顺序不变。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if body.admittedBlockRevision == nil {
                            Label("当前版本不能再次提交。读取更新的笔记版本后可继续修改。",
                                  systemImage: "clock.badge.exclamationmark").foregroundStyle(.secondary)
                        }
                    } else if body.admittedBlockRevision == nil && body.admittedMediaLayoutRevision == nil {
                        Label("该版本的待办状态和布局仅供查看。",
                              systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                    if body.admittedMediaLayoutRevision != nil {
                        if permitsNoteEdit(body.id, body.sequence) {
                            editNoteAssetsButton
                            Text("调整附件或位置时，原有文字、待办和分隔线会保留。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if body.admittedBlockRevision == nil && body.admittedTodoIndices == nil {
                            Label("当前版本不能再次提交。读取更新版本后可继续编辑。",
                                  systemImage: "clock.badge.exclamationmark").foregroundStyle(.secondary)
                        }
                    }
                } else if body.hasReadOnlyAttachments {
                    if body.admittedEditableIndices != nil {
                        if permitsNoteEdit(body.id, body.sequence) {
                            editNoteTextButton
                            Text("仅修改标出的普通段落，原有语音不变。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Label("当前版本不能再次提交。读取更新的笔记版本后可继续修改。",
                                  systemImage: "clock.badge.exclamationmark").foregroundStyle(.secondary)
                        }
                    } else {
                        Label("这条笔记含不支持编辑的语音或文件。未提供读取按钮的附件仅显示信息。",
                              systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                } else if body.admittedEditableIndices != nil || body.admittedMediaLayoutRevision != nil ||
                            body.admittedLinkRevision != nil || body.admittedLinkStructureRevision != nil ||
                            body.admittedParagraphRevision != nil {
                    if permitsNoteEdit(body.id, body.sequence) {
                        if body.admittedEditableIndices != nil {
                            editNoteTextButton
                        }
                        if body.admittedLinkRevision != nil {
                            editNoteLinksButton
                        }
                        if body.admittedLinkStructureRevision != nil {
                            editNoteLinkStructureButton
                        }
                        if body.admittedParagraphRevision != nil && body.admittedBlockRevision == nil {
                            Button("添加或删除微信笔记段落") { openNoteEditor(.paragraphs) }
                                .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                                          noteInlinePreview != nil || noteLinkReview != nil)
                        }
                        if body.admittedMediaLayoutRevision != nil {
                            editNoteAssetsButton
                        }
                    } else if body.admittedBlockRevision == nil {
                        Label("当前版本不能再次提交。同步到更新版本后可继续编辑。",
                              systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                    }
                } else if body.hasLocationBlocks && body.admittedBlockRevision == nil {
                    Label("该版本的位置和正文仅供查看。", systemImage: "info.circle").foregroundStyle(.secondary)
                }
                if noteMediaTask != nil {
                    ProgressView("正在读取微信笔记附件，可能需要一点时间…")
                    Button("取消读取", role: .cancel) { clearNoteMedia() }
                } else if noteMediaFailed {
                    Label("未能预览这项附件。请检查连接或刷新详情后再试。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            } else if noteReadTask != nil {
                ProgressView("正在读取微信笔记正文…")
            } else {
                if noteTarget == nil, versionedReadback != nil {
                    Label("尚未读到较新的微信笔记版本。请下拉刷新。", systemImage: "clock")
                        .foregroundStyle(.secondary)
                } else {
                    Button("读取笔记正文", action: startNoteRead).disabled(noteTarget == nil)
                }
                if noteFailed {
                    Label("未能核对这版笔记的正文，当前只显示摘要和附件信息。请先刷新详情后再试。",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("微信笔记正文")
        }
        .privacySensitive()
    }

    private var editNoteAssetsButton: some View {
        Button("编辑微信笔记附件和位置") { openNoteEditor(.assets) }
            .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                      noteInlinePreview != nil || noteLinkReview != nil)
    }

    private var editNoteTextButton: some View {
        Button("编辑微信笔记文字") { openNoteEditor(.text) }
            .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                      noteInlinePreview != nil || noteLinkReview != nil)
    }

    private var editNoteLinksButton: some View {
        Button("编辑微信笔记网页链接") { openNoteEditor(.links) }
            .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                      noteInlinePreview != nil || noteLinkReview != nil)
    }

    private var editNoteLinkStructureButton: some View {
        Button("添加或移除微信笔记链接") { openNoteEditor(.linkStructure) }
            .disabled(!canEdit || noteMediaTask != nil || noteMediaPreview != nil ||
                      noteInlinePreview != nil || noteLinkReview != nil)
    }

    private func openNoteEditor(_ mode: NoteEditSession.Mode) {
        guard canEdit, let target = noteTarget, let body = visibleNote,
              permitsNoteEdit(body.id, body.sequence), noteMediaTask == nil,
              noteMediaPreview == nil, noteInlinePreview == nil, noteLinkReview == nil else { return }
        let admitted = switch mode {
        case .text: body.admittedEditableIndices != nil
        case .assets: body.admittedMediaLayoutRevision != nil
        case .todos: body.admittedTodoRevision != nil
        case .links: body.admittedLinkRevision != nil
        case .linkStructure: body.admittedLinkStructureRevision != nil
        case .paragraphs: body.admittedParagraphRevision != nil
        case .blocks: body.admittedBlockRevision != nil
        }
        guard admitted else { return }
        noteEditSession = .init(mode: mode, target: target, title: record?.title ?? "",
                                accountName: workspace.accountDisplayName, body: body)
    }

    private func canShowNoteEditor(_ session: NoteEditSession) -> Bool {
        noteEditSession?.id == session.id && noteTarget == session.target && visibleNote == session.body
    }

    private func canApplyNoteEdit(_ session: NoteEditSession) -> Bool {
        canEdit && canShowNoteEditor(session) && permitsNoteEdit(session.target.id, session.target.sequence)
    }

    private func applyNoteEdit(_ edit: CloudFavoriteNoteEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, canApplyNoteEdit(session), edit.account == session.target.account,
              edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.editRevision else { return .notSubmitted }
        let outcome = try await submit(.editNote(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteAssets(_ edit: CloudFavoriteNoteAssetEdit, signal: FileTransferSignal,
                                 to session: NoteEditSession) async throws -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .assets, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id,
              edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedMediaLayoutRevision else { return .notSubmitted }
        let outcome = try await submitAssets(edit, signal)
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteTodos(_ edit: CloudFavoriteNoteTodoEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .todos, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedTodoRevision else { return .notSubmitted }
        let outcome = try await submit(.editNoteTodos(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteLinks(_ edit: CloudFavoriteNoteLinkEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .links, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedLinkRevision else { return .notSubmitted }
        let outcome = try await submit(.editNoteLinks(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteLinkStructure(_ edit: CloudFavoriteNoteLinkStructureEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .linkStructure, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedLinkStructureRevision else { return .notSubmitted }
        let outcome = try await submit(.editNoteLinkStructure(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteParagraphs(_ edit: CloudFavoriteNoteParagraphEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .paragraphs, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedParagraphRevision else { return .notSubmitted }
        let outcome = try await submit(.editNoteParagraphs(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func applyNoteBlocks(_ edit: CloudFavoriteNoteBlockEdit, to session: NoteEditSession) async throws
        -> CloudFavoriteOutcome {
        guard !Task.isCancelled, session.mode == .blocks, canApplyNoteEdit(session),
              edit.account == session.target.account, edit.id == session.target.id, edit.sequence == session.target.sequence,
              edit.revision == session.body.admittedBlockRevision else { return .notSubmitted }
        let outcome = try await submit(.editNoteBlocks(edit))
        finishNoteEdit(outcome, session: session)
        return outcome
    }

    private func finishNoteEdit(_ outcome: CloudFavoriteOutcome, session: NoteEditSession) {
        guard outcome == .accepted, !Task.isCancelled, canShowNoteEditor(session) else { return }
        noteEditSession = nil
        loadedNote = nil
        let target = session.target
        if session.mode == .todos || session.mode == .links || session.mode == .linkStructure ||
            session.mode == .paragraphs || session.mode == .blocks {
            versionedReadback = .init(prior: target)
        }
        noteEditRefresh?.cancel()
        noteEditRefresh = Task { @MainActor in
            let sameConnection = {
                canRead && workspace.account == target.account && workspace.lease == target.lease &&
                    workspace.receptionGeneration == target.generation
            }
            guard !Task.isCancelled, sameConnection() else { return }
            await refresh()
            guard !Task.isCancelled, sameConnection() else { return }
            message = .accepted
        }
    }

    private func chatRecordSection(_ target: ChatRecordTarget) -> some View {
        Section("合并聊天记录") {
            Button("查看微信收藏聊天记录", systemImage: "bubble.left.and.bubble.right") {
                startChatRecord(target)
            }
            .disabled(chatRecordTask != nil || loadedChatRecord != nil)
            if chatRecordTask != nil { ProgressView("正在读取微信收藏聊天记录…") }
            if chatRecordFailed {
                Label("未能读取或核对这条聊天记录。收藏摘要仍可查看。", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func startChatRecord(_ target: ChatRecordTarget) {
        guard chatRecordTarget == target, chatRecordTask == nil, loadedChatRecord == nil else { return }
        chatRecordFailed = false
        let token = UUID()
        chatRecordRequest = token
        chatRecordTask = Task { @MainActor in
            defer {
                if chatRecordRequest == token { chatRecordRequest = nil; chatRecordTask = nil }
            }
            let current = { !Task.isCancelled && chatRecordRequest == token && chatRecordTarget == target }
            guard current() else { return }
            do {
                let transcript = try await workspace.readCloudFavoriteChatRecord(
                    target.id, sequence: target.sequence, revision: target.revision, generation: target.generation, in: inbox)
                guard current() else { return }
                loadedChatRecord = .init(id: token, target: target, transcript: transcript)
            } catch {
                if current() { chatRecordFailed = true }
            }
        }
    }

    private func canShowChatRecord(_ selection: LoadedChatRecord) -> Bool {
        loadedChatRecord?.id == selection.id && chatRecordTarget == selection.target &&
            selection.transcript.matches(id: selection.target.id, sequence: selection.target.sequence,
                                         revision: selection.target.revision)
    }

    private func clearChatRecord() {
        chatRecordTask?.cancel()
        chatRecordTask = nil
        chatRecordRequest = nil
        chatRecordFailed = false
        loadedChatRecord = nil
    }

    private func startNoteRead() {
        guard let target = noteTarget, noteReadTask == nil, visibleNote == nil else { return }
        let token = UUID()
        noteReadID = token
        noteFailed = false
        noteReadTask = Task { @MainActor in
            defer {
                if noteReadID == token { noteReadTask = nil; noteReadID = nil }
            }
            guard !Task.isCancelled, noteTarget == target, noteReadID == token else { return }
            do {
                let result = try await workspace.readCloudFavoriteNoteBody(
                    target.id, sequence: target.sequence, generation: target.generation, in: inbox
                )
                guard !Task.isCancelled, noteTarget == target, noteReadID == token else { return }
                loadedNote = .init(target: target, body: result)
            } catch {
                guard !Task.isCancelled, noteTarget == target, noteReadID == token else { return }
                noteFailed = true
            }
        }
    }

    private func startNoteMedia(_ kind: CloudFavoriteNoteMedia.Kind, position: UInt8) {
        guard let block = kind.block(position: position), let target = noteTarget,
              visibleNote?.blocks.contains(block) == true, noteMediaTask == nil,
              noteMediaPreview == nil, noteInlinePreview == nil else { return }
        noteMediaFailed = false
        let signal: FileTransferSignal
        let staging: AttachmentStaging
        do {
            signal = try FileTransferSignal()
            staging = try AttachmentStaging(name: kind.stagingName, boundary: .atMost(CloudFavoriteNoteMedia.maxBytes),
                                            readable: true)
        } catch {
            noteMediaFailed = true
            return
        }
        let token = UUID()
        noteMediaID = token
        noteMediaSignal = signal
        noteMediaTask = Task { @MainActor in
            defer {
                if noteMediaID == token { noteMediaTask = nil; noteMediaSignal = nil; noteMediaID = nil }
            }
            let current = { !Task.isCancelled && noteMediaID == token && noteTarget == target &&
                            visibleNote?.blocks.contains(block) == true }
            guard current() else { return }
            do {
                let receipt = try await workspace.readCloudFavoriteNoteMedia(
                    target.id, sequence: target.sequence, position: position, kind: kind, generation: target.generation,
                    into: staging, signal: signal, in: inbox
                )
                guard current() else { return }
                let (image, asset) = try await prepareCloudFavoriteVisual(staging, receipt: receipt)
                guard current(), staging.ready(at: staging.url, confirmedBytes: receipt.byteCount) else { return }
                noteMediaPreview = .init(id: token, target: target, receipt: receipt, staging: staging,
                                         image: image, asset: asset)
            } catch {
                guard current() else { return }
                noteMediaFailed = true
            }
        }
    }

    private func standaloneMediaSection(_ target: StandaloneMediaTarget) -> some View {
        Section("收藏原件") {
            Button {
                startStandaloneMedia(target)
            } label: {
                switch target.original.kind {
                case .image:
                    Label("查看微信收藏图片原件", systemImage: "photo")
                case .video:
                    Label(target.original.profile == .sight ? "查看微信收藏短视频原件" : "查看微信收藏视频原件",
                          systemImage: "play.rectangle")
                case .file:
                    Label("读取微信收藏文件原件", systemImage: "doc")
                case .voice:
                    Label("读取微信收藏语音", systemImage: "waveform")
                }
            }
            .disabled(noteMediaTask != nil || standaloneMediaPreview != nil)
            LabeledContent("大小") {
                Text(ByteCountFormatter.string(fromByteCount: Int64(target.original.byteCount), countStyle: .file))
            }
            if noteMediaTask != nil { ProgressView("正在读取微信收藏原件…") }
            if noteMediaFailed {
                Label("未能读取或验证这项原件。收藏摘要仍可查看。", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func startStandaloneMedia(_ target: StandaloneMediaTarget) {
        guard standaloneMediaTarget == target, noteMediaTask == nil, standaloneMediaPreview == nil else { return }
        noteMediaFailed = false
        let signal: FileTransferSignal
        let staging: AttachmentStaging
        do {
            signal = try FileTransferSignal()
            staging = try AttachmentStaging(name: target.original.stagingName, boundary: .exact(target.original.byteCount),
                                            readable: true)
        } catch {
            noteMediaFailed = true
            return
        }
        let token = UUID()
        noteMediaID = token
        noteMediaSignal = signal
        noteMediaTask = Task { @MainActor in
            defer {
                if noteMediaID == token { noteMediaTask = nil; noteMediaSignal = nil; noteMediaID = nil }
            }
            let current = { !Task.isCancelled && noteMediaID == token && standaloneMediaTarget == target }
            guard current() else { return }
            do {
                let receipt = try await workspace.readCloudFavoriteStandaloneMedia(
                    target.id, sequence: target.sequence, original: target.original, generation: target.generation,
                    into: staging, signal: signal, in: inbox)
                guard current() else { return }
                let content = try await prepareCloudFavoriteOriginal(staging, receipt: receipt, voiceSource: .standalone)
                guard current(), staging.ready(at: staging.url, confirmedBytes: receipt.byteCount) else { return }
                standaloneMediaPreview = .init(id: token, target: target, receipt: receipt,
                                               staging: staging, content: content)
            } catch {
                if current() { noteMediaFailed = true }
            }
        }
    }

    private func startNoteAttachment(_ index: UInt8) {
        guard let target = noteTarget, let open = visibleNote?.openableAttachment(at: index),
              let advertisedBytes = open.metadata.byteCount,
              noteMediaTask == nil, noteMediaPreview == nil, noteInlinePreview == nil else { return }
        noteMediaFailed = false
        let signal: FileTransferSignal
        let staging: AttachmentStaging
        do {
            signal = try FileTransferSignal()
            let name = open.kind == .file ? safeCloudNoteExportName(open.metadata) : open.kind.stagingName
            staging = try AttachmentStaging(name: name, boundary: .exact(advertisedBytes), readable: true)
        } catch {
            noteMediaFailed = true
            return
        }
        let token = UUID()
        noteMediaID = token
        noteMediaSignal = signal
        noteMediaTask = Task { @MainActor in
            defer {
                if noteMediaID == token { noteMediaTask = nil; noteMediaSignal = nil; noteMediaID = nil }
            }
            let current = {
                guard !Task.isCancelled, noteMediaID == token, noteTarget == target,
                      let latest = visibleNote?.openableAttachment(at: index) else { return false }
                return latest.revision == open.revision && latest.kind == open.kind && latest.metadata == open.metadata
            }
            guard current() else { return }
            do {
                let receipt = try await workspace.readCloudFavoriteNoteAttachment(
                    target.id, sequence: target.sequence, index: index, revision: open.revision, kind: open.kind,
                    advertisedBytes: advertisedBytes, generation: target.generation, into: staging, signal: signal, in: inbox)
                guard current() else { return }
                let wav: Data?
                if open.kind == .voice {
                    let voiceSource: CloudFavoriteNoteMedia.VoiceSource = open.metadata.kind == .chatVoice
                        ? .noteChatVoice : .note
                    wav = try await decodeCloudFavoriteVoice(staging, byteCount: receipt.byteCount, voiceSource: voiceSource)
                } else { wav = nil }
                guard current(), staging.ready(at: staging.url, confirmedBytes: receipt.byteCount) else { return }
                noteInlinePreview = .init(id: token, target: target, index: index, revision: open.revision,
                                          metadata: open.metadata, receipt: receipt, staging: staging, wav: wav)
            } catch {
                if current() { noteMediaFailed = true }
            }
        }
    }

    private func canShowNoteMedia(_ preview: NoteMediaPreview) -> Bool {
        guard noteMediaPreview?.id == preview.id, noteTarget == preview.target,
              let position = preview.receipt.position,
              let block = preview.receipt.kind.block(position: position),
              visibleNote?.blocks.contains(block) == true else { return false }
        return preview.staging.ready(at: preview.staging.url, confirmedBytes: preview.receipt.byteCount)
    }

    private func canShowStandaloneMedia(_ preview: StandaloneMediaPreview) -> Bool {
        guard standaloneMediaPreview?.id == preview.id, standaloneMediaTarget == preview.target,
              preview.receipt.matches(id: preview.target.id, sequence: preview.target.sequence,
                                      standalone: preview.target.original) else { return false }
        return preview.staging.ready(at: preview.staging.url, confirmedBytes: preview.receipt.byteCount)
    }

    private func canShowInlinePreview(_ preview: NoteInlinePreview) -> Bool {
        guard noteInlinePreview?.id == preview.id, noteTarget == preview.target,
              let latest = visibleNote?.openableAttachment(at: preview.index),
              latest.revision == preview.revision, latest.metadata == preview.metadata,
              latest.kind == preview.receipt.kind else { return false }
        return preview.staging.ready(at: preview.staging.url, confirmedBytes: preview.receipt.byteCount)
    }

    private func clearNoteMedia() {
        noteMediaSignal?.cancel()
        noteMediaTask?.cancel()
        noteMediaID = nil
        noteMediaSignal = nil
        noteMediaTask = nil
        noteMediaPreview = nil
        noteInlinePreview = nil
        standaloneMediaPreview = nil
        noteMediaFailed = false
    }

    private func startNoteLink(block: Int, run: Int, source: CloudFavoriteNoteBody.LinkRun) {
        guard canRead, noteLinkReview == nil, noteEditSession == nil,
              noteMediaTask == nil, noteMediaPreview == nil, noteInlinePreview == nil,
              let target = noteTarget, let body = visibleNote, body.blocks.indices.contains(block),
              case .linkedText(let runs) = body.blocks[block], runs.indices.contains(run),
              runs[run] == source, let url = runs[run].url else { return }
        noteLinkReview = .init(target: target, block: block, run: run, source: runs[run], url: url)
    }

    private func canShowNoteLink(_ selection: NoteLinkReview) -> Bool {
        guard canRead, noteLinkReview?.id == selection.id, noteTarget == selection.target,
              let body = visibleNote, body.blocks.indices.contains(selection.block),
              case .linkedText(let runs) = body.blocks[selection.block], runs.indices.contains(selection.run)
        else { return false }
        return runs[selection.run] == selection.source && runs[selection.run].url?.absoluteString == selection.url.absoluteString
    }

    private func clearNoteRead() {
        noteLinkReview = nil
        noteEditSession = nil
        clearNoteMedia()
        noteReadTask?.cancel()
        noteReadTask = nil
        noteReadID = nil
        loadedNote = nil
        noteFailed = false
    }

    @ViewBuilder private func richSections(_ rich: CloudFavoriteRich) -> some View {
        if let link = rich.webAddress {
            Section("网页") {
                Button {
                    guard canRead else { return }
                    reviewedURL = link
                    showingURL = true
                } label: {
                    Label(link.host(percentEncoded: true) ?? "查看链接", systemImage: "arrow.up.right.square")
                }
                .disabled(!canRead)
            }
        }
        if let location = rich.location {
            Section("位置") {
                if !location.name.isEmpty { Text(verbatim: location.name) }
                if !location.address.isEmpty { Text(verbatim: location.address) }
                Text(verbatim: "\(location.latitude), \(location.longitude)").font(.footnote)
            }
            .textSelection(.enabled)
        }
        if rich.publisher != nil || rich.caption != nil {
            Section("视频号信息") {
                if let author = rich.publisher {
                    LabeledContent("发布者") { Text(verbatim: author) }
                }
                if let caption = rich.caption { Text(verbatim: caption).textSelection(.enabled) }
            }
        }
        if !rich.parts.isEmpty || rich.noteDocument {
            Section(item.type == 18 ? "微信笔记摘要和附件" : "收藏内容") {
                ForEach(Array(rich.parts.enumerated()), id: \.offset) { index, part in
                    VStack(alignment: .leading, spacing: 5) {
                        if item.type == 18 {
                            let appearance = notePartAppearance(part, position: index + 1)
                            Label(appearance.label, systemImage: appearance.icon).font(.headline)
                        }
                        if !part.title.isEmpty {
                            Text(verbatim: part.title).font(item.type == 18 ? .subheadline : .headline)
                        } else if part.body.isEmpty && item.type != 18 {
                            Text(part.kind == 1 ? "文字" : "内容 \(index + 1)").font(.headline)
                        }
                        if !part.body.isEmpty { Text(verbatim: part.body).textSelection(.enabled) }
                        if let format = part.format {
                            LabeledContent("格式") { Text(verbatim: format) }.font(.footnote)
                        }
                        if let count = part.byteCount {
                            LabeledContent("微信标注的大小", value: ByteCountFormatter.string(
                                fromByteCount: Int64(count), countStyle: .file)).font(.footnote)
                        }
                        if part.original {
                            Label("原件尚不能下载", systemImage: "doc").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if rich.noteDocument {
                    Label("这里显示摘要和附件信息，不代表正文的图文顺序。", systemImage: "note.text")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if rich.truncated {
                    Text("仅显示前 64 项。").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func notePartAppearance(_ part: CloudFavoriteRich.Part, position: Int)
        -> (label: LocalizedStringKey, icon: String) {
        switch part.kind {
        case 1: ("文字摘要", "text.alignleft")
        case 2: ("图片", "photo")
        case 4, 15: ("视频", "play.rectangle")
        case 3, 20: ("语音", "waveform")
        case 8: ("文件", "doc")
        default: ("内容 \(position)", "paperclip")
        }
    }

    private func refresh() async {
        clearNoteRead()
        clearChatRecord()
        record = nil; failed = false
        guard canRead else { return }
        do {
            let result = try await workspace.readCloudFavorite(item.id, in: inbox)
            if canRead && !Task.isCancelled { record = result }
        } catch {
            if canRead && !Task.isCancelled { failed = true }
        }
    }
}

@MainActor
private struct CloudFavoriteChatRecordSheet: View {
    let transcript: CloudFavoriteChatRecord
    let current: @MainActor () -> Bool
    let readOriginal: @MainActor (UInt8, AttachmentStaging, FileTransferSignal) async throws -> CloudFavoriteNoteMedia
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scene
    @State private var reviewedLink: ReviewedLink?
    @State private var originalTask: Task<Void, Never>?
    @State private var originalSignal: FileTransferSignal?
    @State private var originalRequest: UUID?
    @State private var readingEntry: UInt8?
    @State private var failedEntry: UInt8?
    @State private var originalPreview: OriginalPreview?

    private struct ReviewedLink: Identifiable {
        let id = UUID()
        let row: Int
        let address: URL
    }

    private struct OriginalPreview: Identifiable {
        let id: UUID
        let entry: UInt8
        let staging: AttachmentStaging
        let receipt: CloudFavoriteNoteMedia
        let content: CloudFavoritePreparedOriginal
    }

    private var active: Bool { scene == .active && current() }

    var body: some View {
        NavigationStack {
            Group {
                if active {
                    List {
                        Section {
                            if transcript.entries.isEmpty {
                                Text("微信没有返回可显示的聊天记录条目。").foregroundStyle(.secondary)
                            }
                            ForEach(Array(transcript.entries.enumerated()), id: \.offset) { index, entry in
                                entryRow(entry, index: index)
                            }
                        } header: {
                            if !transcript.title.isEmpty { Text(verbatim: transcript.title) }
                        } footer: {
                            VStack(alignment: .leading, spacing: 6) {
                                if transcript.truncated {
                                    Text("仅显示微信可读取的部分。")
                                }
                                Text("内容只读。发送者和时间为这条收藏中的标注；仅能按需读取有原件入口的附件。")
                            }
                        }
                    }
                } else {
                    Color.clear
                }
            }
            .navigationTitle("微信收藏聊天记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .sheet(item: $reviewedLink) { link in
            if canOpen(link) {
                CloudFavoriteExternalAddressReview(address: link.address) {
                    guard canOpen(link) else { reviewedLink = nil; return }
                    reviewedLink = nil
                    openURL(link.address)
                }
            }
        }
        .sheet(item: $originalPreview) { preview in
            if canShow(preview) {
                switch preview.content {
                case .visual(let image, let asset):
                    CloudFavoriteNoteMediaViewer(kind: preview.receipt.kind, image: image, asset: asset,
                        retainedFile: preview.staging, standaloneBytes: preview.receipt.byteCount,
                        standaloneProfile: preview.receipt.profile, displayed: { canShow(preview) })
                case .file:
                    CloudFavoriteFileExportReview(noteMetadata: nil, staging: preview.staging,
                        bytes: preview.receipt.byteCount, displayed: { canShow(preview) })
                case .voice(let wav):
                    CloudFavoriteVoicePlaybackReview(noteMetadata: nil, bytes: preview.receipt.byteCount, wav: wav,
                        displayed: { canShow(preview) })
                }
            }
        }
        .onChange(of: active) { _, allowed in
            if !allowed { reviewedLink = nil; clearOriginal() }
        }
        .onDisappear {
            reviewedLink = nil
            clearOriginal()
        }
        .privacySensitive()
    }

    private func entryRow(_ entry: CloudFavoriteChatRecord.Entry, index: Int) -> some View {
        let appearance = appearance(entry.kind)
        return VStack(alignment: .leading, spacing: 5) {
            Label(appearance.label, systemImage: appearance.systemImage).font(.subheadline.weight(.semibold))
            if !entry.sender.isEmpty {
                LabeledContent("标注发送者") { Text(verbatim: entry.sender) }.font(.footnote)
            }
            if !entry.time.isEmpty {
                LabeledContent("标注时间") { Text(verbatim: entry.time) }.font(.footnote)
            }
            if !entry.title.isEmpty { Text(verbatim: entry.title).font(.headline) }
            if !entry.text.isEmpty { Text(verbatim: entry.text).textSelection(.enabled) }
            if let address = entry.webAddress {
                Button("核对网页地址", systemImage: "arrow.up.right.square") {
                    guard active, reviewedLink == nil, originalTask == nil, originalPreview == nil else { return }
                    reviewedLink = .init(row: index, address: address)
                }
                .buttonStyle(.borderless)
                .disabled(originalTask != nil || originalPreview != nil)
            }
            if let slot = UInt8(exactly: index), let original = transcript.openableOriginal(at: slot) {
                Button {
                    startOriginal(slot)
                } label: {
                    switch original.kind {
                    case .image: Label("查看聊天记录图片原件", systemImage: "photo")
                    case .video: Label("查看聊天记录视频原件", systemImage: "play.rectangle")
                    case .file: Label("读取聊天记录文件原件", systemImage: "doc")
                    case .voice: Label("读取聊天记录语音", systemImage: "waveform")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(originalTask != nil || originalPreview != nil || reviewedLink != nil)
                if readingEntry == slot { ProgressView("正在读取聊天记录原件…") }
                if failedEntry == slot {
                    Label("未能读取或核对这项原件。", systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, CGFloat(entry.depth) * 12)
    }

    private func startOriginal(_ slot: UInt8) {
        guard active, originalTask == nil, originalPreview == nil, reviewedLink == nil,
              let original = transcript.openableOriginal(at: slot) else { return }
        failedEntry = nil
        let staging: AttachmentStaging
        let signal: FileTransferSignal
        do {
            signal = try FileTransferSignal()
            staging = try AttachmentStaging(name: original.stagingName, boundary: .exact(original.byteCount), readable: true)
        } catch {
            failedEntry = slot
            return
        }
        let token = UUID()
        originalRequest = token
        originalSignal = signal
        readingEntry = slot
        originalTask = Task { @MainActor in
            defer {
                if originalRequest == token {
                    originalRequest = nil; originalSignal = nil; originalTask = nil; readingEntry = nil
                }
            }
            let permitted = {
                !Task.isCancelled && active && originalRequest == token &&
                    transcript.openableOriginal(at: slot) == original
            }
            guard permitted() else { return }
            do {
                let receipt = try await readOriginal(slot, staging, signal)
                guard permitted(), receipt.matches(chatRecord: transcript, entry: slot) else { return }
                let content = try await prepareCloudFavoriteOriginal(staging, receipt: receipt, voiceSource: .chatRecord)
                guard permitted(), staging.ready(at: staging.url, confirmedBytes: receipt.byteCount) else { return }
                originalPreview = .init(id: token, entry: slot, staging: staging, receipt: receipt, content: content)
            } catch {
                if permitted() { failedEntry = slot }
            }
        }
    }

    private func canShow(_ preview: OriginalPreview) -> Bool {
        active && originalPreview?.id == preview.id && preview.receipt.matches(chatRecord: transcript, entry: preview.entry) &&
            preview.staging.ready(at: preview.staging.url, confirmedBytes: preview.receipt.byteCount)
    }

    private func clearOriginal() {
        originalSignal?.cancel()
        originalTask?.cancel()
        originalSignal = nil; originalTask = nil; originalRequest = nil; readingEntry = nil
        failedEntry = nil; originalPreview = nil
    }

    private func canOpen(_ link: ReviewedLink) -> Bool {
        guard active, reviewedLink?.id == link.id, transcript.entries.indices.contains(link.row),
              let currentAddress = transcript.entries[link.row].webAddress else { return false }
        return currentAddress.absoluteString.utf8.elementsEqual(link.address.absoluteString.utf8)
    }

    private func appearance(_ kind: Int32) -> (label: LocalizedStringKey, systemImage: String) {
        switch kind {
        case 1: ("文字", "text.alignleft")
        case 2: ("图片", "photo")
        case 3, 20: ("语音", "waveform")
        case 4, 15, 16: ("视频", "play.rectangle")
        case 5: ("网页", "link")
        case 6: ("位置", "mappin")
        case 8: ("文件", "doc")
        case 14: ("聊天记录", "bubble.left.and.bubble.right")
        default: ("其他内容", "doc.text")
        }
    }
}

/// Retains the original block structure in the editor and in the explicit
/// review. Only changed, individually admitted text is sent to native.
@MainActor
private struct CloudFavoriteNoteTextEditor: View {
    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let current: () -> Bool
    let permitted: () -> Bool
    let submit: (CloudFavoriteNoteEdit) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var edited: [UInt8: String] = [:]
    @State private var reviewed: CloudFavoriteNoteEdit?
    @State private var task: Task<Void, Never>?
    @State private var outcome: CloudFavoriteOutcome?
    @FocusState private var focused: UInt8?

    private var candidate: CloudFavoriteNoteEdit? { .init(account: account, body: note, updated: edited) }
    private var allowed: Set<UInt8> { Set(note.admittedEditableIndices ?? []) }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let reviewed {
                        Section {
                            ForEach(Array(note.blocks.enumerated()), id: \.offset) { index, block in
                                reviewRow(index, block: block, edit: reviewed)
                            }
                        } header: {
                            Text("核对修改后的内容")
                        } footer: {
                            Text("只保存标出的段落修改；未选中的文字，以及原有链接、待办、分隔线、位置和附件都不变。")
                        }
                    } else {
                        Section {
                            ForEach(Array(note.blocks.enumerated()), id: \.offset) { index, block in
                                editRow(index, block: block)
                            }
                        } header: {
                            Text("按原顺序编辑文字")
                        } footer: {
                            if note.requiresNonblankTextReplacements {
                                Text("只有标出的普通段落能修改。每个修改段落须保留非空文字，修改后的文字合计最多 8 KiB。")
                            } else {
                                Text("只有可编辑的文字块能修改；新文字合计最多 8 KiB，正文至少保留一处非空文字。")
                            }
                        }
                    }
                    if task != nil {
                        ProgressView("正在保存微信笔记文字…")
                    } else if let outcome {
                        Text(outcome.label)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(reviewed == nil ? "编辑微信笔记文字" : "确认修改微信笔记")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(task != nil)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let reviewed {
                            Button("确认保存到微信") { apply(reviewed) }
                                .disabled(task != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") {
                                guard current(), permitted(), let candidate else { return }
                                focused = nil
                                reviewed = candidate
                            }
                            .disabled(candidate == nil || !permitted())
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可编辑", systemImage: "lock")
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .privacySensitive()
    }

    @ViewBuilder private func editRow(_ index: Int, block: CloudFavoriteNoteBody.Block) -> some View {
        switch block {
        case .text(let original):
            let position = UInt8(index)
            VStack(alignment: .leading, spacing: 6) {
                if allowed.contains(position) {
                    Label("第 \(index + 1) 项 · 可编辑文字", systemImage: "pencil").font(.footnote)
                    TextEditor(text: Binding(get: { edited[position] ?? original }, set: { value in
                        guard current(), task == nil, reviewed == nil,
                              value.utf8.count <= max(CloudFavoriteTextNote.maxBytes, original.utf8.count) else { return }
                        edited[position] = value
                    }))
                    .frame(minHeight: 86)
                    .focused($focused, equals: position)
                    .accessibilityLabel("第 \(index + 1) 项可编辑文字")
                } else {
                    Label("第 \(index + 1) 项 · 只读文字", systemImage: "lock").font(.footnote)
                    readOnlyText(original)
                }
            }
        case .image: Label("第 \(index + 1) 项 · 图片（保留）", systemImage: "photo")
        case .video: Label("第 \(index + 1) 项 · 视频（保留）", systemImage: "play.rectangle")
        case .attachment(let attachment): CloudFavoriteNoteAttachmentRow(attachment: attachment)
        case .todo(let text, let checked): FavoriteNoteReadOnlyTodo(text: text, checked: checked)
        case .linkedText(let runs):
            Text(verbatim: runs.map(\.text).joined()).textSelection(.enabled)
        case .divider: Divider().accessibilityLabel("分隔线")
        case .location(let location): CloudFavoriteNoteLocationRow(location: location)
        }
    }

    @ViewBuilder private func reviewRow(_ index: Int, block: CloudFavoriteNoteBody.Block,
                                       edit: CloudFavoriteNoteEdit) -> some View {
        switch block {
        case .text(let original):
            VStack(alignment: .leading, spacing: 6) {
                if let replacement = edit.replacements.first(where: { Int($0.block) == index }) {
                    Label("第 \(index + 1) 项 · 修改后的文字", systemImage: "pencil").font(.footnote)
                    readOnlyText(replacement.text)
                } else {
                    Text("第 \(index + 1) 项 · 文字（不变）").font(.footnote)
                    readOnlyText(original)
                }
            }
        case .image: Label("第 \(index + 1) 项 · 图片（保留）", systemImage: "photo")
        case .video: Label("第 \(index + 1) 项 · 视频（保留）", systemImage: "play.rectangle")
        case .attachment(let attachment): CloudFavoriteNoteAttachmentRow(attachment: attachment)
        case .todo(let text, let checked): FavoriteNoteReadOnlyTodo(text: text, checked: checked)
        case .linkedText(let runs):
            Text(verbatim: runs.map(\.text).joined()).textSelection(.enabled)
        case .divider: Divider().accessibilityLabel("分隔线")
        case .location(let location): CloudFavoriteNoteLocationRow(location: location)
        }
    }

    @ViewBuilder private func readOnlyText(_ value: String) -> some View {
        if value.isEmpty { Text("（空段落）").foregroundStyle(.secondary) }
        else { Text(verbatim: value).textSelection(.enabled) }
    }

    private func apply(_ review: CloudFavoriteNoteEdit) {
        guard task == nil, outcome == nil, current(), permitted(), reviewed?.revision == review.revision,
              reviewed?.replacements == review.replacements else { return }
        task = Task { @MainActor in
            defer { task = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await submit(review)
                if !Task.isCancelled && current() { outcome = result }
            } catch {
                if !Task.isCancelled && current() { outcome = .notSubmitted }
            }
        }
    }
}

/// Published paragraph structure is a separate edit; ordinary text changes
/// and all other blocks remain governed by their existing capabilities.
@MainActor
private struct CloudFavoriteNoteParagraphEditor: View {
    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let structured: Bool
    let current: @MainActor () -> Bool
    let permitted: @MainActor () -> Bool
    let submit: @MainActor (Review) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var additions: [Draft] = []
    @State private var removals: Set<UInt8> = []
    @State private var reviewed: Review?
    @State private var outcome: CloudFavoriteOutcome?
    @State private var task: Task<Void, Never>?
    @FocusState private var focused: UUID?

    enum Review: Equatable {
        case paragraphs(CloudFavoriteNoteParagraphEdit)
        case blocks(CloudFavoriteNoteBlockEdit)

        var planned: [CloudFavoriteNoteParagraphEdit.PlannedBlock] {
            switch self {
            case .paragraphs(let edit): edit.planned
            case .blocks(let edit): edit.planned
            }
        }

        var removals: [UInt8] {
            switch self {
            case .paragraphs(let edit): edit.removals
            case .blocks(let edit): edit.removals
            }
        }
    }

    private struct Draft: Identifiable {
        let id = UUID()
        var before: UInt8
        let kind: CloudFavoriteNoteBlockEdit.Kind
        var text = ""
        var checked = false

        var value: CloudFavoriteNoteBlockEdit.Value {
            switch kind {
            case .text: .text(text)
            case .todo: .todo(text: text, checked: checked)
            case .divider: .divider
            }
        }
    }

    private var candidate: Review? {
        let ordered = additions.enumerated().sorted { lhs, rhs in
            if lhs.element.before == rhs.element.before { return lhs.offset < rhs.offset }
            return lhs.element.before < rhs.element.before
        }
        if structured {
            return CloudFavoriteNoteBlockEdit(account: account, body: note,
                insertions: ordered.map { .init(before: $0.element.before, value: $0.element.value) },
                removals: removals.sorted()).map(Review.blocks)
        }
        return CloudFavoriteNoteParagraphEdit(account: account, body: note,
            insertions: ordered.map { .init(before: $0.element.before, text: $0.element.text) },
            removals: removals.sorted()).map(Review.paragraphs)
    }

    private var availableChanges: Bool {
        additions.count + removals.count < CloudFavoriteNoteParagraphEdit.maxChanges
    }
    private var removable: Set<UInt8> {
        Set((structured ? note.admittedBlockRemovals : note.admittedParagraphRemovals) ?? [])
    }
    private var insertable: [CloudFavoriteNoteBlockEdit.Kind] {
        if structured { return note.admittedBlockInsertionKinds }
        return note.admitsParagraphInsertion ? [.text] : []
    }
    private var editorTitle: LocalizedStringKey {
        structured ? "编辑微信笔记正文结构" : "添加或删除微信笔记段落"
    }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let reviewed { reviewSections(reviewed) }
                    else { editorSections }
                    if task != nil { ProgressView(structured ? "正在保存微信笔记正文结构…" : "正在保存微信笔记段落…") }
                    if let outcome { Text(outcome.label) }
                }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle(reviewed == nil ? editorTitle : "确认正文顺序")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(task != nil)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let reviewed {
                            Button("确认保存到微信") { apply(reviewed) }
                                .disabled(task != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") {
                                guard current(), permitted(), let candidate else { return }
                                focused = nil
                                reviewed = candidate
                            }
                            .disabled(candidate == nil || !permitted())
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可编辑", systemImage: "lock")
            }
        }
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
        .privacySensitive()
    }

    @ViewBuilder private var editorSections: some View {
        Section {
            ForEach(Array(note.blocks.enumerated()), id: \.offset) { index, block in
                let slot = UInt8(index)
                VStack(alignment: .leading, spacing: 6) {
                    Text("原第 \(index + 1) 项").font(.caption).foregroundStyle(.secondary)
                    blockPreview(block)
                    if removable.contains(slot) {
                        Button(removals.contains(slot) ? "保留此项" : "标记删除此项",
                               systemImage: removals.contains(slot) ? "arrow.uturn.backward" : "minus.circle") {
                            guard current(), permitted() else { return }
                            if removals.contains(slot) { removals.remove(slot) }
                            else if availableChanges { removals.insert(slot) }
                        }
                        .buttonStyle(.borderless)
                        .disabled(!permitted() || !(removals.contains(slot) || availableChanges))
                        if removals.contains(slot) {
                            Label("将在确认后删除", systemImage: "trash").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("现有正文")
        }
        if !insertable.isEmpty {
            Section {
                ForEach($additions) { $draft in
                    Picker("插入到", selection: $draft.before) {
                        ForEach(0...note.blocks.count, id: \.self) { slot in
                            if slot == note.blocks.count { Text("正文末尾").tag(UInt8(slot)) }
                            else { Text("原第 \(slot + 1) 项之前").tag(UInt8(slot)) }
                        }
                    }
                    switch draft.kind {
                    case .text:
                        TextEditor(text: boundedText($draft.text))
                            .focused($focused, equals: draft.id)
                            .frame(minHeight: 82)
                            .accessibilityLabel("新增段落")
                    case .todo:
                        TextField("待办内容（一行）", text: boundedText($draft.text))
                            .focused($focused, equals: draft.id)
                        Toggle("已完成", isOn: $draft.checked)
                    case .divider:
                        Label("分隔线", systemImage: "minus")
                    }
                    Button("撤销添加此项", systemImage: "minus.circle") {
                        guard current(), permitted() else { return }
                        additions.removeAll { $0.id == draft.id }
                    }
                    .buttonStyle(.borderless)
                }
                if structured {
                    Menu {
                        if insertable.contains(.text) { Button("添加段落") { add(.text) } }
                        if insertable.contains(.todo) { Button("添加待办事项") { add(.todo) } }
                        if insertable.contains(.divider) { Button("添加分隔线") { add(.divider) } }
                    } label: {
                        Label("添加正文项目", systemImage: "plus")
                    }
                    .disabled(!availableChanges || !permitted())
                } else {
                    Button("添加段落", systemImage: "plus") { add(.text) }
                        .disabled(!availableChanges || !permitted())
                }
            } header: {
                Text(structured ? "新增正文项目" : "新增普通段落")
            } footer: {
                Text("相同插入位置的内容按添加顺序排列。最多增删 16 项，新增文字合计最多 8 KiB。")
            }
        }
        if !additions.isEmpty || !removals.isEmpty, candidate == nil {
            Label(structured ? "请检查新增文字、单行待办和正文上限，并保留至少一项内容。" :
                       "请填写新增段落并保留至少一项有内容的正文或可支持的附件。", systemImage: "info.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func add(_ kind: CloudFavoriteNoteBlockEdit.Kind) {
        guard current(), permitted(), availableChanges, insertable.contains(kind) else { return }
        let draft = Draft(before: UInt8(note.blocks.count), kind: kind)
        additions.append(draft)
        if kind != .divider { focused = draft.id }
    }

    private func boundedText(_ text: Binding<String>) -> Binding<String> {
        Binding(get: { text.wrappedValue }, set: { value in
            guard current(), permitted(), value.utf8.count <= CloudFavoriteTextNote.maxBytes else { return }
            text.wrappedValue = value
        })
    }

    @ViewBuilder private func reviewSections(_ edit: Review) -> some View {
        Section {
            ForEach(Array(edit.planned.enumerated()), id: \.offset) { index, row in
                VStack(alignment: .leading, spacing: 5) {
                    if let existing = row.existing {
                        Text("第 \(index + 1) 项 · 保留原第 \(Int(existing) + 1) 项")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label("第 \(index + 1) 项 · 新增", systemImage: "plus.circle").font(.caption)
                    }
                    blockPreview(row.block)
                }
            }
        } header: {
            Text("核对保存后的完整顺序")
        } footer: {
            Text(structured ? "只增删已核对的正文项目。保留内容和原待办状态不变；不会修改独立标题。" :
                     "只增删已核对的普通段落。保留的段落、链接和附件不变；不会提交独立标题修改。")
        }
        if !edit.removals.isEmpty {
            Section(structured ? "将删除的原正文项目" : "将删除的原段落") {
                ForEach(edit.removals, id: \.self) { original in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("原第 \(Int(original) + 1) 项").font(.caption).foregroundStyle(.secondary)
                        blockPreview(note.blocks[Int(original)])
                    }
                }
            }
        }
        if task == nil, outcome == nil {
            Button("返回修改") { reviewed = nil }
        }
    }

    @ViewBuilder private func blockPreview(_ block: CloudFavoriteNoteBody.Block) -> some View {
        switch block {
        case .text(let text):
            if text.isEmpty { Text("（空段落）").foregroundStyle(.secondary) }
            else { Text(verbatim: text).textSelection(.enabled) }
        case .linkedText(let runs):
            Text(verbatim: runs.map(\.text).joined()).textSelection(.enabled)
        case .image: Label("图片（保留）", systemImage: "photo")
        case .video: Label("视频（保留）", systemImage: "play.rectangle")
        case .attachment(let attachment): CloudFavoriteNoteAttachmentRow(attachment: attachment)
        case .location(let location): CloudFavoriteNoteLocationRow(location: location)
        case .todo(let text, let checked): FavoriteNoteReadOnlyTodo(text: text, checked: checked)
        case .divider: Divider().accessibilityLabel("分隔线")
        }
    }

    private func apply(_ edit: Review) {
        guard task == nil, outcome == nil, current(), permitted(), reviewed == edit else { return }
        task = Task { @MainActor in
            defer { task = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await submit(edit)
                if !Task.isCancelled, current() { outcome = result }
            } catch {
                if !Task.isCancelled, current() { outcome = .notSubmitted }
            }
        }
    }
}

/// Local check boxes are only a proposal. Saving sends the reviewed state
/// changes, then the detail view reads a newer body from WeChat.
@MainActor
private struct CloudFavoriteNoteTodoEditor: View {
    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let current: () -> Bool
    let permitted: () -> Bool
    let submit: (CloudFavoriteNoteTodoEdit) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var changed: [UInt8: Bool] = [:]
    @State private var changedText: [UInt8: String] = [:]
    @State private var reviewed: CloudFavoriteNoteTodoEdit?
    @State private var writing: Task<Void, Never>?
    @State private var outcome: CloudFavoriteOutcome?

    private var candidate: CloudFavoriteNoteTodoEdit? {
        .init(account: account, body: note, updated: changed, updatedText: changedText)
    }
    private var canEditText: Bool { note.admittedTodoTextIndices != nil }
    private var editing: Bool { current() && permitted() && reviewed == nil && writing == nil }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let reviewed {
                        Section {
                            ForEach(reviewed.updates, id: \.block) { change in
                                if case .todo(let text, let before) = note.blocks[Int(change.block)] {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("第 \(Int(change.block) + 1) 项").font(.footnote).foregroundStyle(.secondary)
                                        if let replacement = change.text {
                                            LabeledContent("原待办文字") { Text(verbatim: text).textSelection(.enabled) }
                                            LabeledContent("新待办文字") { Text(verbatim: replacement).textSelection(.enabled) }
                                        } else {
                                            Text(verbatim: text.isEmpty ? " " : text).textSelection(.enabled)
                                        }
                                        if before == change.checked {
                                            Text(before ? "保持已完成" : "保持未完成")
                                        } else {
                                            Text("\(before ? "已完成" : "未完成") → \(change.checked ? "已完成" : "未完成")")
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("核对修改前后的待办")
                        } footer: {
                            Text("只保存列出的待办修改。未选中的待办、其他文字、附件和顺序不会改变。")
                        }
                    } else {
                        Section {
                            ForEach(Array(note.blocks.enumerated()), id: \.offset) { index, block in
                                if case .todo(let text, let original) = block {
                                    todoRow(index: UInt8(index), text: text, original: original)
                                }
                            }
                        } header: {
                            Text("待办事项")
                        } footer: {
                            Text(canEditText
                                 ? "待办文字须为非空单行，修改的文字合计最多 8 KiB。先预览，再确认保存。"
                                 : "勾选不会立即修改微信。先预览修改，再确认保存。")
                        }
                    }
                    if writing != nil {
                        ProgressView("正在保存待办修改…")
                    } else if let outcome {
                        Text(outcome.label)
                    }
                }
                .navigationTitle(reviewed == nil ? (canEditText ? "编辑待办" : "修改待办状态") : "确认待办修改")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if reviewed != nil && outcome == nil {
                            Button("返回调整") { reviewed = nil }.disabled(writing != nil)
                        } else {
                            Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(writing != nil)
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let reviewed {
                            Button("确认保存到微信") { apply(reviewed) }
                                .disabled(writing != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") {
                                guard current(), permitted(), let candidate else { return }
                                reviewed = candidate
                            }
                            .disabled(candidate == nil || !permitted())
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可修改", systemImage: "lock")
            }
        }
        .interactiveDismissDisabled(writing != nil)
        .onDisappear { writing?.cancel() }
        .privacySensitive()
    }

    @ViewBuilder private func todoRow(index: UInt8, text: String, original: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("第 \(Int(index) + 1) 项").font(.footnote).foregroundStyle(.secondary)
            if note.admittedTodoIndices?.contains(index) == true {
                let textEditable = note.admittedTodoTextIndices?.contains(index) == true
                if textEditable {
                    TextField("待办文字", text: Binding(get: { changedText[index] ?? text }, set: { value in
                        guard editing, value.utf8.count <= max(FavoriteNoteStructure.maxTaskBytes, text.utf8.count)
                        else { return }
                        changedText[index] = value.utf8.elementsEqual(text.utf8) ? nil : value
                    }))
                    .disabled(!editing)
                }
                Toggle(isOn: Binding(get: { changed[index] ?? original }, set: { value in
                    guard editing else { return }
                    changed[index] = value == original ? nil : value
                })) {
                    if textEditable { Text("已完成") }
                    else { Text(verbatim: text.isEmpty ? " " : text) }
                }
                .disabled(!editing)
            } else {
                FavoriteNoteReadOnlyTodo(text: text, checked: original)
                Text("此项只读").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func apply(_ edit: CloudFavoriteNoteTodoEdit) {
        guard current(), permitted(), writing == nil, outcome == nil,
              reviewed?.revision == edit.revision, reviewed?.updates == edit.updates else { return }
        writing = Task { @MainActor in
            defer { writing = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await submit(edit)
                if !Task.isCancelled && current() { outcome = result }
            } catch {
                if !Task.isCancelled && current() { outcome = .notSubmitted }
            }
        }
    }
}

/// The edited text and address are a local proposal until the separate
/// version-bound confirmation is submitted.
@MainActor
private struct CloudFavoriteNoteLinkEditor: View {
    typealias Slot = CloudFavoriteNoteBody.LinkSlot
    typealias Value = CloudFavoriteNoteLinkEdit.Value

    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let current: () -> Bool
    let permitted: () -> Bool
    let submit: (CloudFavoriteNoteLinkEdit) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var drafted: [Slot: Value] = [:]
    @State private var review: CloudFavoriteNoteLinkEdit?
    @State private var writing: Task<Void, Never>?
    @State private var outcome: CloudFavoriteOutcome?

    private var candidate: CloudFavoriteNoteLinkEdit? { .init(account: account, body: note, updated: drafted) }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let review {
                        Section {
                            ForEach(review.updates, id: \.slot) { change in
                                if let original = note.linkRun(at: change.slot), let oldAddress = original.url,
                                   let newAddress = FavoriteNoteWebLink.address(change.value.address) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("第 \(change.slot.block + 1) 个内容块 · 链接片段 \(change.slot.run + 1)")
                                            .font(.footnote).foregroundStyle(.secondary)
                                        LabeledContent("原显示文字") { Text(verbatim: original.text) }
                                        LabeledContent("新显示文字") { Text(verbatim: change.value.text) }
                                        Text("原实际地址").font(.footnote).foregroundStyle(.secondary)
                                        addressText(oldAddress)
                                        Text("新实际地址").font(.footnote).foregroundStyle(.secondary)
                                        addressText(newAddress)
                                        if newAddress.scheme == "http" {
                                            Label("新地址使用未加密的 HTTP。", systemImage: "exclamationmark.triangle")
                                                .font(.footnote)
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("核对链接的新显示文字和实际地址")
                        } footer: {
                            Text("只保存列出的已有链接。其他文字、待办、分隔线和附件都不变，不会打开网页。")
                        }
                    } else {
                        Section {
                            ForEach(note.admittedLinkSlots ?? [], id: \.self) { slot in
                                if let original = note.linkRun(at: slot), let address = original.address {
                                    editRow(slot: slot, original: .init(text: original.text, address: address))
                                }
                            }
                        } header: {
                            Text("可编辑的已有链接")
                        } footer: {
                            Text("显示文字须为单行非空文本，最多 256 字节；只接受 HTTP 或 HTTPS 地址（每项最多 2 KiB）。所有修改合计最多 8 KiB，不访问网页。")
                        }
                    }
                    if writing != nil { ProgressView("正在保存微信笔记网页链接…") }
                    else if let outcome { Text(outcome.label) }
                }
                .navigationTitle(review == nil ? "编辑微信笔记网页链接" : "确认修改微信笔记网页链接")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if review != nil && outcome == nil {
                            Button("返回调整") { review = nil }.disabled(writing != nil)
                        } else {
                            Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(writing != nil)
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let review {
                            Button("确认保存到微信") { apply(review) }
                                .disabled(writing != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") {
                                guard current(), permitted(), let candidate else { return }
                                review = candidate
                            }
                            .disabled(candidate == nil || !permitted())
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可修改", systemImage: "lock")
            }
        }
        .interactiveDismissDisabled(writing != nil)
        .onDisappear { writing?.cancel() }
        .privacySensitive()
    }

    private func addressText(_ url: URL) -> some View {
        Text(verbatim: url.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
    }

    private func editRow(slot: Slot, original: Value) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("第 \(slot.block + 1) 个内容块 · 链接片段 \(slot.run + 1)")
                .font(.footnote).foregroundStyle(.secondary)
            TextField("链接显示文字", text: Binding(get: { drafted[slot]?.text ?? original.text }, set: { text in
                let previous = drafted[slot] ?? original
                set(.init(text: text, address: previous.address), at: slot, original: original)
            }))
            TextField("网页地址", text: Binding(get: { drafted[slot]?.address ?? original.address }, set: { address in
                let previous = drafted[slot] ?? original
                set(.init(text: previous.text, address: address), at: slot, original: original)
            }))
            .keyboardType(.URL)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
        }
        .disabled(!permitted())
    }

    private func set(_ value: Value, at slot: Slot, original: Value) {
        guard current(), permitted(), review == nil, writing == nil,
              note.admittedLinkSlots?.contains(slot) == true else { return }
        drafted[slot] = value == original ? nil : value
    }

    private func apply(_ edit: CloudFavoriteNoteLinkEdit) {
        guard current(), permitted(), writing == nil, outcome == nil,
              review?.revision == edit.revision, review?.updates == edit.updates else { return }
        writing = Task { @MainActor in
            defer { writing = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await submit(edit)
                if !Task.isCancelled && current() { outcome = result }
            } catch {
                if !Task.isCancelled && current() { outcome = .notSubmitted }
            }
        }
    }
}

@MainActor
private struct CloudFavoriteNoteLinkStructureEditor: View {
    typealias Slot = CloudFavoriteNoteBody.LinkSlot

    private struct Addition: Identifiable {
        let id = UUID()
        var text = ""
        var address = ""
    }

    private enum RemovalChoice: Hashable {
        case unchanged, keepText, deleteText
    }

    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let current: () -> Bool
    let permitted: () -> Bool
    let submit: (CloudFavoriteNoteLinkStructureEdit) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var drafted: [Addition] = []
    @State private var removed: [Slot: Bool] = [:]
    @State private var review: CloudFavoriteNoteLinkStructureEdit?
    @State private var writing: Task<Void, Never>?
    @State private var outcome: CloudFavoriteOutcome?

    private var candidate: CloudFavoriteNoteLinkStructureEdit? {
        .init(account: account, body: note, additions: drafted.map {
            .init(text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), address: $0.address)
        }, removals: removed)
    }

    private var editing: Bool { current() && permitted() && review == nil && writing == nil }
    private var canAddOperation: Bool { drafted.count + removed.count < FavoriteNoteWebLink.maxLinks }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let review {
                        if !review.removals.isEmpty {
                            Section("核对将移除的链接") {
                                ForEach(review.removals, id: \.slot) { change in
                                    if let original = note.linkRun(at: change.slot), let address = original.url {
                                        VStack(alignment: .leading, spacing: 5) {
                                            slotText(change.slot)
                                            LabeledContent("原显示文字") { Text(verbatim: original.text) }
                                            Text("原实际地址").font(.footnote).foregroundStyle(.secondary)
                                            addressText(address)
                                            if change.keepText {
                                                LabeledContent("保存后保留为纯文字") { Text(verbatim: original.text) }
                                            } else {
                                                Text("保存后删除链接和显示文字").foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if !review.additions.isEmpty {
                            Section("核对追加到笔记末尾的链接") {
                                ForEach(Array(review.additions.enumerated()), id: \.offset) { index, entry in
                                    if let address = FavoriteNoteWebLink.address(entry.address) {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text("追加顺序 \(index + 1)").font(.footnote).foregroundStyle(.secondary)
                                            LabeledContent("新显示文字") { Text(verbatim: entry.text) }
                                            Text("新实际地址").font(.footnote).foregroundStyle(.secondary)
                                            addressText(address)
                                            if address.scheme == "http" {
                                                Label("此地址使用未加密的 HTTP。", systemImage: "exclamationmark.triangle")
                                                    .font(.footnote)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        Section {
                            Text(note.hasStructuralBlocks
                                 ? "只保存列出的链接变更。待办、分隔线、位置和附件不变，也不会打开网页。"
                                 : "只保存列出的新增和移除操作，不会打开网页。")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        if let slots = note.admittedLinkRemovalSlots {
                            Section {
                                ForEach(slots, id: \.self) { slot in
                                    if let original = note.linkRun(at: slot), let address = original.url {
                                        VStack(alignment: .leading, spacing: 6) {
                                            slotText(slot)
                                            Text(verbatim: original.text)
                                            addressText(address)
                                            Picker("处理方式", selection: removalBinding(slot)) {
                                                Text("不修改").tag(RemovalChoice.unchanged)
                                                Text("移除链接，保留文字").tag(RemovalChoice.keepText)
                                                Text("删除链接和文字").tag(RemovalChoice.deleteText)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text("移除已获准编辑的链接")
                            }
                            .disabled(!editing)
                        }
                        if note.admitsLinkAppend {
                            Section {
                                ForEach($drafted) { $entry in
                                    let id = entry.id
                                    VStack(alignment: .leading, spacing: 6) {
                                        TextField("链接显示文字", text: $entry.text)
                                        TextField("网页地址", text: $entry.address)
                                            .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                                        Button("撤销新增", role: .destructive) {
                                            if editing { drafted.removeAll { $0.id == id } }
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                                Button("添加网页链接", systemImage: "plus") {
                                    if editing, note.admitsLinkAppend, canAddOperation { drafted.append(Addition()) }
                                }
                                .disabled(!canAddOperation)
                            } header: {
                                Text("追加到笔记末尾")
                            } footer: {
                                Text("每个新链接独立成段，按上列顺序追加。文字须为非空单行，只接受 HTTP 或 HTTPS 地址。")
                            }
                            .disabled(!editing)
                        }
                    }
                    if writing != nil { ProgressView("正在保存微信笔记链接…") }
                    else if let outcome { Text(outcome.label) }
                }
                .navigationTitle(review == nil ? "添加或移除微信笔记链接" : "确认增删微信笔记链接")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if review != nil && outcome == nil {
                            Button("返回调整") { review = nil }.disabled(writing != nil)
                        } else {
                            Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(writing != nil)
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let review {
                            Button("确认保存到微信") { apply(review) }
                                .disabled(writing != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") {
                                guard editing, let candidate else { return }
                                review = candidate
                            }
                            .disabled(!editing || candidate == nil)
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可修改", systemImage: "lock")
            }
        }
        .interactiveDismissDisabled(writing != nil)
        .onDisappear { writing?.cancel() }
        .privacySensitive()
    }

    private func removalBinding(_ slot: Slot) -> Binding<RemovalChoice> {
        Binding(get: {
            guard let keep = removed[slot] else { return .unchanged }
            return keep ? .keepText : .deleteText
        }, set: { choice in
            guard editing, note.admittedLinkRemovalSlots?.contains(slot) == true else { return }
            switch choice {
            case .unchanged: removed[slot] = nil
            case .keepText, .deleteText:
                guard removed[slot] != nil || canAddOperation else { return }
                removed[slot] = (choice == .keepText)
            }
        })
    }

    private func slotText(_ slot: Slot) -> some View {
        Text("第 \(slot.block + 1) 个内容块 · 链接片段 \(slot.run + 1)")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func addressText(_ url: URL) -> some View {
        Text(verbatim: url.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
    }

    private func apply(_ edit: CloudFavoriteNoteLinkStructureEdit) {
        guard current(), permitted(), writing == nil, outcome == nil, review?.revision == edit.revision,
              review?.additions == edit.additions, review?.removals == edit.removals else { return }
        writing = Task { @MainActor in
            defer { writing = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await submit(edit)
                if !Task.isCancelled && current() { outcome = result }
            } catch {
                if !Task.isCancelled && current() { outcome = .notSubmitted }
            }
        }
    }
}

/// Only supported object rows have move/remove controls. An immutable
/// review freezes original bytes and location proofs before any write.
@MainActor
private struct CloudFavoriteNoteAssetEditor: View {
    private enum ObjectKind: Equatable { case image, video, pdf, location }

    private static let fileTypes: [UTType] = {
        var types: [UTType] = [.jpeg, .png, .mpeg4Movie, .pdf, .heic, .heif, .quickTimeMovie]
        if let m4v = UTType(filenameExtension: "m4v", conformingTo: .movie), !types.contains(m4v) {
            types.append(m4v)
        }
        return types
    }()

    private enum Added {
        case media(MixedNoteUploadStaging.PreparedEditAsset)
        case pdf(MixedNoteUploadStaging.PreparedPDF)
        case location(CloudFavoriteLocationReference)

        var kind: ObjectKind {
            switch self {
            case .media(let prepared): prepared.asset.format.kind == .image ? .image : .video
            case .pdf: .pdf
            case .location: .location
            }
        }

        var byteCount: Int {
            switch self {
            case .media(let prepared): prepared.asset.byteCount
            case .pdf(let file): file.byteCount
            case .location: 0
            }
        }
    }

    private enum Entry: Identifiable {
        enum ID: Hashable { case existing(UInt8), added(UUID) }
        case existing(UInt8)
        case added(UUID, Added)

        var id: ID {
            switch self {
            case .existing(let index): .existing(index)
            case .added(let id, _): .added(id)
            }
        }
    }

    private struct Review: Identifiable {
        let id = UUID()
        let entries: [Entry]
        let removed: [UInt8]
        let locations: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy]
        let edit: CloudFavoriteNoteAssetEdit

        var uploadsCompatibilityCopies: Bool {
            entries.contains { entry in
                if case .added(_, .media(let prepared)) = entry { return prepared.requiresCompatibilityCopy }
                return false
            }
        }
    }

    let account: String
    let accountName: String
    let title: String
    let note: CloudFavoriteNoteBody
    let current: () -> Bool
    let permitted: () -> Bool
    let locationChoices: () -> [CloudFavorite]
    let reviewLocation: (CloudFavoriteLocationReference) async throws -> CloudFavoriteLocationCopy
    let submit: (CloudFavoriteNoteAssetEdit, FileTransferSignal) async throws -> CloudFavoriteOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [Entry]
    @State private var files = false
    @State private var choosingLocation = false
    @State private var photo: PhotosPickerItem?
    @State private var movie: PhotosPickerItem?
    @State private var importing: Task<Void, Never>?
    @State private var review: Review?
    @State private var preparingReview: Task<Void, Never>?
    @State private var failedReview = false
    @State private var writing: Task<Void, Never>?
    @State private var transfer: FileTransferSignal?
    @State private var outcome: CloudFavoriteOutcome?
    @State private var failedImport = false

    init(account: String, accountName: String, title: String, note: CloudFavoriteNoteBody,
         current: @escaping () -> Bool, permitted: @escaping () -> Bool,
         locationChoices: @escaping () -> [CloudFavorite],
         reviewLocation: @escaping (CloudFavoriteLocationReference) async throws -> CloudFavoriteLocationCopy,
         submit: @escaping (CloudFavoriteNoteAssetEdit, FileTransferSignal) async throws -> CloudFavoriteOutcome) {
        self.account = account
        self.accountName = accountName
        self.title = title
        self.note = note
        self.current = current
        self.permitted = permitted
        self.locationChoices = locationChoices
        self.reviewLocation = reviewLocation
        self.submit = submit
        _entries = State(initialValue: note.blocks.indices.map { .existing(UInt8($0)) })
    }

    private var editing: Bool {
        current() && permitted() && review == nil && importing == nil && preparingReview == nil && writing == nil
    }
    private var resourceCount: Int { entries.lazy.filter { entryKind($0) != nil }.count }
    private var remaining: Int {
        CloudFavoriteMixedNote.maxMediaBytes - entries.reduce(0) { remaining, entry in
            if case .added(_, let asset) = entry { remaining + asset.byteCount } else { remaining }
        }
    }
    private var canAddObject: Bool { editing && entries.count < 64 && resourceCount < CloudFavoriteMixedNote.maxAssets }
    private var canAdd: Bool { canAddObject && remaining > 1 }

    private func entryKind(_ entry: Entry) -> ObjectKind? {
        switch entry {
        case .added(_, let asset): asset.kind
        case .existing(let index):
            switch note.blocks[Int(index)] {
            case .text, .linkedText, .todo, .divider: nil
            case .location: .location
            case .attachment(let attachment): attachment.isLayoutPDF ? .pdf : nil
            case .image: .image
            case .video: .video
            }
        }
    }

    private func mediaLabel(_ kind: ObjectKind) -> (name: String, icon: String) {
        switch kind {
        case .image: ("图片", "photo")
        case .video: ("视频", "play.rectangle")
        case .pdf: ("PDF", "doc")
        case .location: ("位置", "location")
        }
    }

    @ViewBuilder private func pdfDetails(_ name: String, bytes: Int64) -> some View {
        Text(verbatim: name).textSelection(.enabled)
        Text("\(bytes.formatted()) 字节").font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func existingPDFDetails(_ index: UInt8) -> some View {
        if case .attachment(let attachment) = note.blocks[Int(index)], attachment.isLayoutPDF,
           let size = attachment.byteCount {
            pdfDetails(attachment.title, bytes: Int64(size))
        }
    }

    @ViewBuilder private func existingLocationDetails(_ index: UInt8) -> some View {
        if case .location(let location) = note.blocks[Int(index)] {
            CloudFavoriteNoteLocationRow(location: location)
        }
    }

    var body: some View {
        NavigationStack {
            if current() {
                Form {
                    Section("目标微信收藏") {
                        LabeledContent("账号", value: accountName)
                        LabeledContent("笔记") {
                            if title.isEmpty { Text("未命名笔记") }
                            else { Text(verbatim: title) }
                        }
                        LabeledContent("收藏编号") { Text(verbatim: String(note.id)) }
                    }
                    if let review {
                        Section {
                            layoutRows(review.entries, editable: false, locations: review.locations)
                        } header: {
                            Text("确认保存后的笔记顺序")
                        } footer: {
                            Text(review.uploadsCompatibilityCopies
                                 ? "确认后才会上传标明的兼容副本。本机原件不变；原有文字、待办状态和分隔线会保留，彼此顺序不变。"
                                 : "原有文字、待办状态和分隔线会保留，彼此顺序不变。")
                        }
                        if !review.removed.isEmpty {
                            Section("将从这条笔记中移除") {
                                ForEach(review.removed, id: \.self) { index in
                                    if let kind = entryKind(.existing(index)) {
                                        let appearance = mediaLabel(kind)
                                        VStack(alignment: .leading, spacing: 6) {
                                            Label("原第 \(Int(index) + 1) 项 · \(appearance.name)", systemImage: appearance.icon)
                                            if kind == .pdf { existingPDFDetails(index) }
                                            if kind == .location { existingLocationDetails(index) }
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Section("调整笔记顺序") {
                            if entries.isEmpty {
                                Text("至少保留一项内容才能保存，不能清空笔记。").foregroundStyle(.secondary)
                            } else if resourceCount > CloudFavoriteMixedNote.maxAssets {
                                Text("保存后位置和附件合计最多 16 项。").foregroundStyle(.secondary)
                            }
                            layoutRows(entries, editable: true)
                        }
                        selectionSection
                    }
                    if writing != nil {
                        ProgressView("正在保存微信笔记布局…")
                    } else if preparingReview != nil {
                        ProgressView("正在核对收藏位置，尚未提交…")
                    } else if failedReview {
                        Label("未能核对这版布局或所选位置的原版本，未提交。位置变更后请同步并重新选择。",
                              systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                    } else if let outcome {
                        Text(outcome.label)
                    }
                }
                .navigationTitle(review == nil ? "编辑附件和位置" : "确认修改笔记布局")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if review != nil && outcome == nil {
                            Button("返回编辑") { review = nil }.disabled(writing != nil)
                        } else {
                            Button(outcome == nil ? "取消" : "关闭") { dismiss() }.disabled(writing != nil)
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if let review {
                            Button(review.uploadsCompatibilityCopies ? "确认上传副本并保存" : "确认保存到微信") {
                                apply(review)
                            }
                                .disabled(writing != nil || outcome != nil || !permitted())
                        } else {
                            Button("预览修改") { startReview() }
                                .disabled(!editing || entries.isEmpty || !hasChanges ||
                                          resourceCount > CloudFavoriteMixedNote.maxAssets)
                        }
                    }
                }
            } else {
                ContentUnavailableView("此版微信笔记暂不可编辑", systemImage: "lock")
            }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: Self.fileTypes) { result in
            guard canAdd else { return }
            guard case .success(let url) = result else { failedImport = true; return }
            add { budget in
                if url.pathExtension.lowercased() == "pdf" {
                    return .pdf(try await MixedNoteUploadStaging.prepareSelectedPDF(url, maximumBytes: budget))
                }
                return .media(try await MixedNoteUploadStaging.prepareSelectedEditURL(url, maximumBytes: budget))
            }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            add { budget in
                guard let selection = try await item.loadTransferable(type: CloudNoteEditPhotoSelection.self)
                else { throw MixedNoteUploadStaging.Issue.invalid }
                return .media(try await MixedNoteUploadStaging.prepareSelectedEditFile(selection.file, maximumBytes: budget))
            }
        }
        .onChange(of: movie) { _, item in
            guard let item else { return }
            movie = nil
            add { budget in
                guard let selection = try await item.loadTransferable(type: CloudNoteEditVideoSelection.self)
                else { throw MixedNoteUploadStaging.Issue.invalid }
                return .media(try await MixedNoteUploadStaging.prepareSelectedEditFile(selection.file, maximumBytes: budget))
            }
        }
        .sheet(isPresented: $choosingLocation) {
            if current(), permitted() {
                FavoriteNoteDraftLocationPicker(accountName: accountName, favorites: locationChoices()) { reference in
                    addLocation(reference)
                }
            }
        }
        .interactiveDismissDisabled(writing != nil)
        .onDisappear { importing?.cancel(); preparingReview?.cancel(); transfer?.cancel(); writing?.cancel() }
        .privacySensitive()
    }

    private var selectionSection: some View {
        Section {
            Group {
                PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                    Label("从相册添加图片", systemImage: "photo")
                }
                PhotosPicker(selection: $movie, matching: .videos, preferredItemEncoding: .current) {
                    Label("从相册添加视频", systemImage: "play.rectangle")
                }
                Button { if canAdd { files = true } } label: {
                    Label("从文件添加附件", systemImage: "folder")
                }
            }.disabled(!canAdd)
            Button {
                if canAddObject { choosingLocation = true }
            } label: {
                Label("从微信收藏添加位置", systemImage: "location")
            }
            .disabled(!canAddObject)
            if importing != nil {
                ProgressView("正在本机核对并准备附件，尚未上传…")
            } else if failedImport {
                Label("未能加入附件。请检查格式、大小和视频时长；若相册无法读取该文件，可尝试从文件添加。",
                      systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        } footer: {
            Text("JPEG、PNG、MP4 和 PDF 使用原件。HEIC、HEIF、MOV 和 M4V 会在本机生成 JPEG 或 MP4 兼容副本，预览确认后才上传。上传的图片不超过 16 MiB，视频和 PDF 不超过 24 MiB。位置只能从已同步的微信收藏选择，不使用设备定位。")
        }
    }

    @ViewBuilder private func layoutRows(_ rows: [Entry], editable: Bool,
                                         locations: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy] = [:]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
            VStack(alignment: .leading, spacing: 6) {
                if let kind = entryKind(entry) {
                    let appearance = mediaLabel(kind)
                    HStack {
                        Label("第 \(index + 1) 项 · \(appearance.name)", systemImage: appearance.icon)
                        Spacer()
                        if editable {
                            Menu {
                                if index > 0 {
                                    Button("上移", systemImage: "arrow.up") { move(entry.id, by: -1) }
                                }
                                if index + 1 < entries.count {
                                    Button("下移", systemImage: "arrow.down") { move(entry.id, by: 1) }
                                }
                                Button("从笔记移除", systemImage: "trash", role: .destructive) { remove(entry.id) }
                            } label: { Image(systemName: "ellipsis.circle") }
                                .accessibilityLabel("第 \(index + 1) 项操作")
                                .disabled(!editing)
                        }
                    }
                    switch entry {
                    case .existing(let original):
                        Text("原第 \(Int(original) + 1) 项 · 保留").font(.footnote).foregroundStyle(.secondary)
                        if kind == .pdf { existingPDFDetails(original) }
                        if kind == .location { existingLocationDetails(original) }
                    case .added(_, .location(let reference)):
                        Text("新增位置 · 收藏编号 \(reference.id)").font(.footnote).foregroundStyle(.secondary)
                        if let copy = locations[reference] { CloudFavoriteNoteLocationRow(location: copy.location) }
                    case .added(_, .pdf(let file)):
                        Text("新增 PDF").font(.footnote).foregroundStyle(.secondary)
                        pdfDetails(file.name, bytes: Int64(file.byteCount))
                    case .added(_, .media(let prepared)):
                        let asset = prepared.asset
                        let format = asset.format == .jpg ? "JPEG" : asset.format.rawValue.uppercased()
                        let count = asset.original.count.formatted()
                        if prepared.requiresCompatibilityCopy {
                            Label("新增 \(format) 兼容副本 · \(count) 字节", systemImage: "doc.on.doc")
                                .font(.footnote)
                            Text("源文件为 \(prepared.sourceExtension.uppercased())，本机原件不会改动。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text("新增 \(format) 原件 · \(count) 字节")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if let thumbnail = UIImage(data: asset.thumbnail) {
                            Image(uiImage: thumbnail).resizable().scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 160, alignment: .leading)
                                .accessibilityHidden(true)
                        }
                    }
                } else if case .existing(let original) = entry {
                    switch note.blocks[Int(original)] {
                    case .text(let text):
                        Text("第 \(index + 1) 项 · 保留原文字").font(.footnote)
                        if text.isEmpty { Text("（空段落）").foregroundStyle(.secondary) }
                        else { Text(verbatim: text).textSelection(.enabled) }
                    case .attachment(let attachment):
                        CloudFavoriteNoteAttachmentRow(attachment: attachment)
                    case .linkedText(let runs):
                        Text("第 \(index + 1) 项 · 保留含链接的原文字").font(.footnote)
                        Text(verbatim: runs.map(\.text).joined()).textSelection(.enabled)
                    case .todo(let text, let checked):
                        Text("第 \(index + 1) 项 · 保留原待办").font(.footnote)
                        FavoriteNoteReadOnlyTodo(text: text, checked: checked)
                    case .divider:
                        Text("第 \(index + 1) 项 · 保留原分隔线").font(.footnote)
                        Divider().accessibilityLabel("分隔线")
                    case .location(let location):
                        CloudFavoriteNoteLocationRow(location: location)
                    case .image, .video:
                        EmptyView()
                    }
                }
            }
        }
    }

    private var hasChanges: Bool { entries.map(\.id) != note.blocks.indices.map { .existing(UInt8($0)) } }

    private func move(_ id: Entry.ID, by shift: Int) {
        guard editing, let index = entries.firstIndex(where: { $0.id == id }),
              entryKind(entries[index]) != nil, entries.indices.contains(index + shift) else { return }
        entries.swapAt(index, index + shift)
    }

    private func remove(_ id: Entry.ID) {
        guard editing, let index = entries.firstIndex(where: { $0.id == id }),
              entryKind(entries[index]) != nil else { return }
        entries.remove(at: index)
    }

    private func add(_ select: @escaping (Int) async throws -> Added) {
        guard canAdd else { return }
        let budget = remaining
        failedImport = false
        importing = Task { @MainActor in
            defer { importing = nil }
            guard !Task.isCancelled, current(), permitted() else { return }
            do {
                let result = try await select(budget)
                guard !Task.isCancelled, current(), permitted(), review == nil, entries.count < 64,
                      resourceCount < CloudFavoriteMixedNote.maxAssets, result.byteCount <= remaining else { return }
                entries.append(.added(UUID(), result))
            } catch {
                if !Task.isCancelled && current() { failedImport = true }
            }
        }
    }

    private func addLocation(_ reference: CloudFavoriteLocationReference) {
        guard choosingLocation, canAddObject, reference.valid,
              locationChoices().contains(where: { $0.locationCopyReference == reference })
        else { failedReview = true; choosingLocation = false; return }
        entries.append(.added(UUID(), .location(reference)))
        failedReview = false
        choosingLocation = false
    }

    private func startReview() {
        guard editing, hasChanges, !entries.isEmpty, resourceCount <= CloudFavoriteMixedNote.maxAssets else { return }
        let proposal = entries
        failedReview = false
        preparingReview = Task { @MainActor in
            defer { preparingReview = nil }
            let stillCurrent = {
                !Task.isCancelled && current() && permitted() && review == nil &&
                    entries.map(\.id) == proposal.map(\.id)
            }
            guard stillCurrent() else { return }
            do {
                var locations: [CloudFavoriteLocationReference: CloudFavoriteLocationCopy] = [:]
                for entry in proposal {
                    guard case .added(_, .location(let reference)) = entry, locations[reference] == nil else { continue }
                    guard stillCurrent() else { return }
                    let copy = try await reviewLocation(reference)
                    guard stillCurrent() else { return }
                    guard copy.account == account, copy.reference == reference else { throw NativeIssue.unavailable }
                    locations[reference] = copy
                }
                var retained = Set<UInt8>()
                var media: [Data] = []
                var layout: [CloudFavoriteNoteAssetEdit.Block] = []
                for entry in proposal {
                    switch entry {
                    case .existing(let original):
                        retained.insert(original)
                        layout.append(.existing(original))
                    case .added(_, .media(let prepared)):
                        let asset = prepared.asset
                        let original = media.count
                        media += [asset.original, asset.thumbnail]
                        layout.append(.asset(asset.format, original: original, thumbnail: original + 1))
                    case .added(_, .pdf(let file)):
                        let original = media.count
                        media.append(file.original)
                        layout.append(.file(name: file.name, original: original))
                    case .added(_, .location(let reference)):
                        guard let copy = locations[reference] else { throw NativeIssue.unavailable }
                        layout.append(.location(copy))
                    }
                }
                guard stillCurrent() else { return }
                guard let edit = CloudFavoriteNoteAssetEdit(account: account, body: note, layout: layout, media: media)
                else { throw NativeIssue.unavailable }
                let removed = note.blocks.indices.map(UInt8.init).filter { !retained.contains($0) }
                review = .init(entries: proposal, removed: removed, locations: locations, edit: edit)
            } catch {
                if stillCurrent() { failedReview = true }
            }
        }
    }

    private func apply(_ confirmed: Review) {
        guard current(), permitted(), writing == nil, outcome == nil, review?.id == confirmed.id else { return }
        guard let signal = try? FileTransferSignal() else { outcome = .notSubmitted; return }
        transfer = signal
        writing = Task { @MainActor in
            defer { writing = nil; transfer = nil }
            guard !Task.isCancelled, current(), permitted(), review?.id == confirmed.id else { return }
            do {
                let result = try await submit(confirmed.edit, signal)
                if !Task.isCancelled && current() { outcome = result }
            } catch {
                if !Task.isCancelled && current() { outcome = .notSubmitted }
            }
        }
    }
}

private struct CloudFavoriteExternalAddressReview: View {
    let address: URL
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("实际地址") {
                    Text(verbatim: address.absoluteString).font(.footnote.monospaced()).textSelection(.enabled)
                    if address.scheme?.lowercased() == "http" {
                        Label("此地址使用未加密的 HTTP。", systemImage: "exclamationmark.triangle")
                    }
                }
                Button("继续打开", action: open)
            }
            .navigationTitle("打开外部链接")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        .privacySensitive()
    }
}

private struct CloudFavoriteNoteLinkedParagraph: View {
    let runs: [CloudFavoriteNoteBody.LinkRun]
    let review: (Int) -> Void

    var body: some View {
        Text(paragraph)
            .environment(\.openURL, OpenURLAction { marker in
                guard marker.scheme == "xiaomei-note-link", marker.host(percentEncoded: false) == "review",
                      let index = Int(marker.lastPathComponent), runs.indices.contains(index),
                      marker.absoluteString == markerText(index), runs[index].url != nil else { return .discarded }
                review(index)
                return .handled
            })
    }

    private var paragraph: AttributedString {
        var string = AttributedString()
        for (index, run) in runs.enumerated() {
            var span = AttributedString(run.text)
            if run.url != nil { span.link = URL(string: markerText(index)) }
            string += span
        }
        return string
    }

    // Never put the external address in the tappable text's URL handler.
    private func markerText(_ index: Int) -> String { "xiaomei-note-link://review/\(index)" }
}

struct CloudFavoriteNoteLocationRow: View {
    let location: CloudFavoriteNoteBody.Location

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("位置", systemImage: "location")
            if !location.name.isEmpty {
                Text(verbatim: location.name).textSelection(.enabled)
            }
            if !location.address.isEmpty {
                Text(verbatim: location.address).textSelection(.enabled).foregroundStyle(.secondary)
            }
            LabeledContent("纬度") { Text(verbatim: String(location.latitude)).textSelection(.enabled) }
            LabeledContent("经度") { Text(verbatim: String(location.longitude)).textSelection(.enabled) }
            Text("以上为微信报告的坐标，坐标系未验证。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct CloudFavoriteNoteAttachmentRow: View {
    let attachment: CloudFavoriteNoteBody.Attachment

    private var label: LocalizedStringKey {
        switch attachment.kind {
        case .voice: "语音"
        case .chatVoice: "聊天语音"
        case .file: attachment.isLayoutPDF ? "PDF" : "文件"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label, systemImage: attachment.kind == .file ? "doc" : "waveform")
            if !attachment.title.isEmpty {
                Text(verbatim: attachment.title).textSelection(.enabled)
            }
            if attachment.format != nil || attachment.byteCount != nil {
                let size = attachment.byteCount.map {
                    ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
                }
                Text(verbatim: [attachment.format?.uppercased(), size].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// Display names never select a path, an app, or a preview. For uncommon
/// or executable-looking extensions export the verified bytes as a .bin copy.
private func safeCloudNoteExportName(_ attachment: CloudFavoriteNoteBody.Attachment) -> String {
    let ordinary: Set<String> = ["pdf", "txt", "rtf", "csv", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                                 "jpg", "jpeg", "png", "gif", "heic", "mp4", "mp3", "wav", "zip", "7z", "rar"]
    guard let format = attachment.format, ordinary.contains(format) else { return "微信笔记文件.bin" }
    let title = attachment.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if AttachedFile.validName(title), title.utf8.count <= 120, !title.hasPrefix("."),
       let dot = title.lastIndex(of: "."), title[title.index(after: dot)...].lowercased() == format {
        return title
    }
    return "微信笔记文件." + format
}

private func decodeCloudFavoriteVoice(_ staging: AttachmentStaging, byteCount: UInt64,
                                      voiceSource: CloudFavoriteNoteMedia.VoiceSource) async throws -> Data {
    let worker = Task.detached(priority: .userInitiated) { () throws -> Data in
        try Task.checkCancellation()
        let limit = Int(CloudFavoriteNoteMedia.Kind.voice.maxBytes)
        let source = try staging.readBoundedCopy(at: staging.url, confirmedBytes: byteCount, maximum: limit)
        guard VoiceWave.acceptsEncoded(source), voiceSource.acceptsPrefix(source)
        else { throw NativeIssue.unavailable }
        let reply = source.withUnsafeBytes { bytes in
            let input = bytes.bindMemory(to: UInt8.self)
            return xm_decode_imported_silk(input.baseAddress, input.count)
        }
        defer { xm_session_reply_free(reply) }
        try Task.checkCancellation()
        guard let bytes = reply.bytes, (46...VoiceWave.maxBytes).contains(reply.len)
        else { throw NativeIssue.unavailable }
        let wav = Data(bytes: bytes, count: reply.len)
        guard VoiceWave.accepts(wav) else { throw NativeIssue.unavailable }
        return wav
    }
    return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
}

@MainActor
private struct CloudFavoriteFileExportReview: View {
    let noteMetadata: CloudFavoriteNoteBody.Attachment?
    let staging: AttachmentStaging
    let bytes: UInt64
    let displayed: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var exporting = false
    @State private var exported = false

    private var active: Bool {
        scene == .active && displayed() && staging.ready(at: staging.url, confirmedBytes: bytes)
    }

    var body: some View {
        NavigationStack {
            Group {
                if active {
                    Form {
                        Section {
                            if let noteMetadata {
                                CloudFavoriteNoteAttachmentRow(attachment: noteMetadata)
                            } else {
                                LabeledContent("文件大小") {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                }
                            }
                            LabeledContent("导出副本的名称") { Text(verbatim: staging.name) }
                        }
                        Section {
                            Button("存到文件", systemImage: "folder") {
                                guard active, !exporting else { return }
                                exported = false
                                exporting = true
                            }
                            if exported {
                                Label("已导出文件副本", systemImage: "checkmark.circle")
                            }
                        } footer: {
                            Text("请选择保存位置。应用不会预览、打开或分享这个文件。")
                        }
                    }
                } else {
                    Color.clear
                }
            }
            .navigationTitle(noteMetadata == nil ? "导出微信收藏文件" : "导出微信笔记文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .sheet(isPresented: $exporting) {
            if active, staging.ready(at: staging.url, confirmedBytes: bytes) {
                VerifiedAttachmentExporter(file: staging) { saved in
                    exporting = false
                    if active { exported = saved }
                }
            }
        }
        .onChange(of: active) { _, allowed in
            if !allowed { exporting = false; exported = false }
        }
        .privacySensitive()
    }
}

@MainActor
private struct CloudFavoriteVoicePlaybackReview: View {
    let noteMetadata: CloudFavoriteNoteBody.Attachment?
    let bytes: UInt64
    let wav: Data
    let displayed: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var player = VoicePlayer()
    @State private var playbackFailed = false

    private var active: Bool { scene == .active && displayed() }

    var body: some View {
        NavigationStack {
            Group {
                if active {
                    Form {
                        Section {
                            if let noteMetadata {
                                CloudFavoriteNoteAttachmentRow(attachment: noteMetadata)
                            } else {
                                LabeledContent("语音大小") {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                }
                            }
                        }
                        Section {
                            Button(player.playing ? "停止" : "播放", systemImage: player.playing ? "stop.fill" : "play.fill") {
                                guard active else { return }
                                playbackFailed = false
                                if player.playing { player.stop() }
                                else {
                                    do { try player.start(wav) }
                                    catch { player.stop(); playbackFailed = true }
                                }
                            }
                            if player.playing {
                                ProgressView(value: player.progress).accessibilityLabel("语音播放进度")
                            } else if playbackFailed {
                                Label("无法播放这段语音。", systemImage: "exclamationmark.circle")
                            }
                        }
                    }
                } else {
                    Color.clear
                }
            }
            .navigationTitle(noteMetadata == nil ? "微信收藏语音" : "微信笔记语音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task(id: player.playing) {
            while !Task.isCancelled && active && player.playing {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                if !Task.isCancelled && active { player.tick() }
            }
        }
        .onChange(of: active) { _, allowed in if !allowed { player.stop() } }
        .onDisappear { player.stop() }
        .privacySensitive()
    }
}

private enum CloudFavoritePreparedOriginal {
    case visual(UIImage?, AVURLAsset?)
    case file
    case voice(Data)
}

@MainActor
private func prepareCloudFavoriteOriginal(_ staging: AttachmentStaging, receipt: CloudFavoriteNoteMedia,
                                          voiceSource: CloudFavoriteNoteMedia.VoiceSource) async throws -> CloudFavoritePreparedOriginal {
    switch receipt.kind {
    case .image, .video:
        let (image, asset) = try await prepareCloudFavoriteVisual(staging, receipt: receipt)
        return .visual(image, asset)
    case .file:
        // Opaque bytes only; nothing is parsed, opened or executed.
        return .file
    case .voice:
        return .voice(try await decodeCloudFavoriteVoice(staging, byteCount: receipt.byteCount, voiceSource: voiceSource))
    }
}

@MainActor
private func prepareCloudFavoriteVisual(_ staging: AttachmentStaging, receipt: CloudFavoriteNoteMedia)
    async throws -> (UIImage?, AVURLAsset?) {
    switch receipt.kind {
    case .image:
        guard let bitmap = await makeCloudNoteBitmap(staging, receipt: receipt) else { throw NativeIssue.unavailable }
        return (UIImage(cgImage: bitmap), nil)
    case .video:
        guard cloudNoteIsMP4(staging, byteCount: receipt.byteCount) else { throw NativeIssue.unavailable }
        let local = PrivateClip.localAsset(staging.url)
        guard try await local.load(.isPlayable),
              try await !local.loadTracks(withMediaType: .video).isEmpty else { throw NativeIssue.unavailable }
        let duration = try await local.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw NativeIssue.unavailable }
        return (nil, local)
    case .file, .voice:
        throw NativeIssue.unavailable
    }
}

/// Decode only an admitted app-owned still image, limiting image and
/// thumbnail dimensions. Decoding never treats original bytes as HTML or a URL.
private func makeCloudNoteBitmap(_ staging: AttachmentStaging, receipt: CloudFavoriteNoteMedia) async -> CGImage? {
    let decode = Task.detached(priority: .userInitiated) { () -> CGImage? in
        guard !Task.isCancelled,
              let data = try? staging.readBoundedCopy(at: staging.url, confirmedBytes: receipt.byteCount,
                                                     maximum: Int(CloudFavoriteNoteMedia.Kind.image.maxBytes)),
              let source = CGImageSourceCreateWithData(data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let actual = CGImageSourceGetType(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...12_000).contains(width), (1...12_000).contains(height), width * height <= 80_000_000
        else { return nil }
        let expected: UTType
        switch receipt.format {
        case .jpg, .jpeg: expected = .jpeg
        case .png: expected = .png
        case .mp4, .file, .silk: return nil
        }
        guard actual as String == expected.identifier, !Task.isCancelled else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
        ] as CFDictionary)
    }
    return await withTaskCancellationHandler { await decode.value } onCancel: { decode.cancel() }
}

/// Check only the bounded header of the same held descriptor. The video
/// remains on disk and is handed to AVFoundation with external references forbidden.
private func cloudNoteIsMP4(_ staging: AttachmentStaging, byteCount: UInt64) -> Bool {
    guard staging.ready(at: staging.url, confirmedBytes: byteCount) else { return false }
    var header = [UInt8](repeating: 0, count: 512)
    let count = header.withUnsafeMutableBytes { buffer in
        Darwin.pread(staging.descriptor, buffer.baseAddress, buffer.count, 0)
    }
    return count >= 16 && CloudFavoriteNoteMedia.validMP4Header(header.prefix(count))
}

@MainActor
private struct CloudFavoriteNoteMediaViewer: View {
    let kind: CloudFavoriteNoteMedia.Kind
    let image: UIImage?
    let asset: AVURLAsset?
    let retainedFile: AttachmentStaging
    let standaloneBytes: UInt64?
    let standaloneProfile: CloudFavoriteStandaloneOriginal.Profile?
    let displayed: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var player: AVPlayer?
    @State private var exporting = false
    @State private var exported = false

    private var active: Bool { scene == .active && displayed() }
    private var title: LocalizedStringKey {
        if standaloneProfile == .sight { return "微信收藏短视频" }
        if standaloneBytes != nil { return kind == .image ? "微信收藏图片" : "微信收藏视频" }
        return kind == .image ? "微信笔记图片" : "微信笔记视频"
    }
    private var canExport: Bool {
        guard active, let standaloneBytes else { return false }
        return retainedFile.ready(at: retainedFile.url, confirmedBytes: standaloneBytes)
    }

    var body: some View {
        NavigationStack {
            Group {
                if !active {
                    Color.clear
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit().accessibilityLabel(title)
                } else if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                if standaloneBytes != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("存到文件", systemImage: "folder") {
                            guard canExport, !exporting else { return }
                            player?.pause()
                            exported = false
                            exporting = true
                        }
                        .disabled(!canExport || exporting)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if active, exported {
                    Label("已导出原件副本", systemImage: "checkmark.circle").font(.footnote)
                        .padding(.vertical, 8)
                }
            }
        }
        .sheet(isPresented: $exporting) {
            if canExport {
                VerifiedAttachmentExporter(file: retainedFile) { saved in
                    exporting = false
                    if canExport { exported = saved }
                }
            }
        }
        .onChange(of: active) { _, allowed in
            if !allowed { exporting = false; exported = false }
        }
        .task(id: active) {
            stopPlayback()
            guard active, let asset, !Task.isCancelled else { return }
            let playback = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            playback.allowsExternalPlayback = false
            player = playback
        }
        .onDisappear { stopPlayback(); withExtendedLifetime(retainedFile) {} }
        .privacySensitive()
    }

    private func stopPlayback() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

private extension CloudFavoriteOutcome {
    var label: LocalizedStringKey {
        switch self {
        case .accepted: "微信已接受操作"
        case .rejected: "微信拒绝了操作。"
        case .notSubmitted: "未提交。请重新读取详情后再试。"
        case .needsReview: "写入结果待确认。请在官方微信核对，不要重复提交。"
        }
    }
}

/// Only receipts already scoped and sanitized by NativeWorkspace reach here.
struct CloudFavoriteInlineSaveResultView: View {
    let receipt: CloudFavoriteReceipt

    var body: some View {
        switch receipt.outcome {
        case .accepted:
            Text("已保存并核实微信云端收藏。")
        case .notSubmitted:
            Text("此次未提交。请检查微信连接和要保存的内容。")
        case .rejected:
            if receipt.inlineSaveIssue == .registrationResourcesRefused {
                Text("微信明确拒绝了这次保存，并返回了资源相关状态。请先在官方微信核对，不要反复提交。")
            } else {
                Text("微信明确拒绝了这次保存，具体原因未得到核实。小而美不会自动重发。")
            }
        case .needsReview:
            if let id = receipt.id, id > 0 {
                LabeledContent("微信返回的收藏编号", value: String(id))
                Text("内容尚未核实。可在「收藏」点「按微信返回的编号查询」；这不会重新保存。")
            } else if receipt.inlineSaveIssue == .registrationUnconfirmed {
                Text("未能核实微信是否收到这次保存。请先在官方微信核对，不要重复提交。")
            } else {
                Text("保存结果待确认。请先在官方微信核对，不要重复提交。")
            }
        }
    }
}

@MainActor
private struct CloudFavoriteEditor: View {
    enum Mode: String, Identifiable {
        case text, tags, editText, link, editLink
        var id: String { rawValue }
        var isLink: Bool { self == .link || self == .editLink }
        var isNew: Bool { self == .text || self == .link }
        var title: LocalizedStringKey {
            switch self {
            case .text: "新建微信文字收藏"
            case .tags: "编辑微信收藏标签"
            case .editText: "编辑微信收藏文字"
            case .link: "新建微信网页收藏"
            case .editLink: "编辑微信网页收藏"
            }
        }
    }
    enum Draft { case text(String), tags([String]), link(String, String) }

    let mode: Mode
    let account: String
    let save: (Draft) async throws -> CloudFavoriteReceipt
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var title: String
    @State private var confirm = false
    @State private var sending = false
    @State private var receipt: CloudFavoriteReceipt?
    @State private var pendingWriteBlocked = false

    init(mode: Mode, account: String, initial: String, initialTitle: String = "",
         save: @escaping (Draft) async throws -> CloudFavoriteReceipt) {
        self.mode = mode
        self.account = account
        self.save = save
        _text = State(initialValue: initial)
        _title = State(initialValue: initialTitle)
    }

    private var tags: [String]? {
        FavoritesLibrary.cleanTags(text.components(separatedBy: CharacterSet(charactersIn: "，,")))
    }
    private var canSubmit: Bool {
        valid && !sending && !pendingWriteBlocked && receipt?.outcome != .needsReview && receipt?.outcome != .accepted
    }
    private var valid: Bool {
        switch mode {
        case .tags: tags != nil
        case .link, .editLink:
            FavoriteContent.validText(title.trimmingCharacters(in: .whitespacesAndNewlines), max: 256, empty: false) &&
                ChatWebLink.plainAddress(text) != nil
        case .text, .editText: FavoriteContent.validText(text, max: 8192, empty: false)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if mode == .tags {
                        TextField("标签，用逗号分隔", text: $text)
                    } else if mode.isLink {
                        TextField("标题", text: $title)
                        TextField("https://", text: $text)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityLabel("网页地址")
                    } else {
                        TextEditor(text: $text).frame(minHeight: 160).accessibilityLabel("内容")
                    }
                } footer: {
                    LabeledContent("微信账号", value: account)
                }
                if pendingWriteBlocked {
                    Text("此次未提交：上次写入待确认。请先在「收藏」核对，不要重复提交。")
                } else if let receipt {
                    if mode.isNew {
                        CloudFavoriteInlineSaveResultView(receipt: receipt)
                    } else if receipt.outcome == .accepted {
                        Text("已读回并核实微信收藏修改。")
                    } else if receipt.outcome == .needsReview {
                        Text("未能核实修改结果。请先在官方微信核对这条收藏，不要重复提交。")
                    } else {
                        Text(receipt.outcome.label)
                    }
                }
                if sending { ProgressView() }
            }
            .navigationTitle(mode.title)
            .interactiveDismissDisabled(sending)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存到微信") { confirm = true }
                        .disabled(!canSubmit)
                }
            }
            .confirmationDialog("确认写入当前微信账号？", isPresented: $confirm) {
                Button("保存到微信") {
                    if mode.isLink {
                        perform(.link(title.trimmingCharacters(in: .whitespacesAndNewlines),
                                      text.trimmingCharacters(in: .whitespacesAndNewlines)))
                    } else if mode != .tags { perform(.text(text)) }
                    else if let tags { perform(.tags(tags)) }
                }
                Button("取消", role: .cancel) {}
            }
        }
        .privacySensitive()
    }

    private func perform(_ command: Draft) {
        guard canSubmit else { return }
        sending = true
        Task { @MainActor in
            defer { sending = false }
            do { receipt = try await save(command) }
            catch CloudFavoritesCache.Issue.pendingWrite { pendingWriteBlocked = true }
            catch { receipt = .init(outcome: .notSubmitted, id: nil) }
        }
    }
}
