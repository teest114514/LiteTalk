import SwiftUI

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

    func readCloudFavorite(_ id: UInt32, verifyingFavoriteSave operation: UUID? = nil,
                           in store: DemoStore) async throws -> CloudFavoriteRecord {
        guard !Task.isCancelled, displayedFavoritesInbox === store, phase == .connected,
              let owner = link, receptionGeneration != 0, id != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let generation = receptionGeneration
        var payload: [String: Any] = [
            "action": "cloud_favorite_detail", "id": id, "account": account, "generation": generation,
        ]
        if let operation {
            payload["verify_favorite_save"] = CloudFavoriteCommand.operationToken(operation)
        }
        let reply = try await owner.call(payload)
        guard displayedFavoritesInbox === store, receptionGeneration == generation,
              acceptsRead(reply, owner: owner, request: request), reply.kind == "cloud_favorite_detail",
              reply.account == account, let record = reply.cloudFavoriteDetail, record.id == id,
              record.valid else { throw NativeIssue.unavailable }
        return record
    }

    func writeCloudFavoriteReceipt(_ command: CloudFavoriteCommand, in store: DemoStore) async throws -> CloudFavoriteReceipt {
        let notSubmitted = CloudFavoriteReceipt(outcome: .notSubmitted, id: nil)
        let needsReview = CloudFavoriteReceipt(outcome: .needsReview, id: nil)
        let expectedAccount = account
        let cache = CloudFavoritesCache(account: expectedAccount)
        guard try cache.load().permitsOfferedWrite(command) else { return notSubmitted }
        guard !Task.isCancelled, !cloudFavoritesWriting, displayedFavoritesInbox === store,
              phase == .connected, let owner = link, receptionGeneration != 0,
              command.scopedAccount.map({ $0 == expectedAccount }) ?? true else { return notSubmitted }
        cloudFavoritesWriting = true
        defer { cloudFavoritesWriting = false }
        let request = lease
        let generation = receptionGeneration
        let review = try cache.begin(command)
        // If the app drops this reply, the durable review stays pending across restarts.
        let reply: NativeReply
        do {
            reply = try await owner.call([
                "action": "cloud_favorite_write", "account": expectedAccount, "generation": generation,
                "command": command.payload(operation: review.operation),
            ])
        } catch { return needsReview }
        guard !Task.isCancelled, displayedFavoritesInbox === store, receptionGeneration == generation,
              account == expectedAccount, acceptsRead(reply, owner: owner, request: request),
              reply.kind == "cloud_favorite_write", reply.account == expectedAccount,
              let result = reply.cloudFavoriteWrite else { return needsReview }
        let inlineIssue = result.admittedInlineSaveIssue(for: review.kind)
        let rejectionCode = result.admittedSaveRejectionCode(for: review.kind)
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
            if review.kind == "save_text" || review.kind == "save_link" {
                do {
                    if let id = try cache.recordInlineSaveAcknowledgement(review, receipt: result) {
                        return .init(outcome: .needsReview, id: id, inlineSaveIssue: inlineIssue)
                    }
                } catch { return needsReview }
                return .init(outcome: .needsReview, id: nil,
                             inlineSaveIssue: inlineIssue == .registrationUnconfirmed ? inlineIssue : nil)
            }
            return needsReview
        }
        do { try cache.finish(review, receipt: result) }
        catch { return needsReview }
        return .init(outcome: result.outcome, id: result.id, deleteResults: result.deleteResults,
                     tagResults: result.tagResults, inlineSaveIssue: inlineIssue,
                     saveRejectionCode: rejectionCode)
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
    @State private var running: Task<Void, Never>?
    @State private var syncProgress: SyncProgress?
    @State private var syncIncomplete = false
    @State private var syncWasStopped = false
    @State private var restartSyncPrompt: TagIndexScope?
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
    @State private var confirmedSaveLookup: AcknowledgedLookupTarget?
    @State private var libraryVisible = false
    @State private var entryReads = CloudFavoriteEntryReads<TagIndexScope>()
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
    private var acknowledgedLookupTarget: AcknowledgedLookupTarget? {
        guard let scope = tagIndexScope, let review = currentSnapshot?.pending, let id = review.acknowledgedSaveID
        else { return nil }
        return .init(scope: scope, review: review, id: id)
    }
    private var canWrite: Bool {
        tagIndexScope != nil && running == nil && !workspace.cloudFavoritesWriting &&
            currentSnapshot != nil && currentSnapshot?.pending == nil && failure != .cache
    }

    private var canRestartSync: Bool {
        tagIndexScope != nil && running == nil && acknowledgedLookup == nil && !workspace.cloudFavoritesWriting &&
            failure != .cache && failure != .full && currentSnapshot.map { !$0.key.isEmpty } == true
    }

    private var entrySyncScope: TagIndexScope? {
        guard libraryVisible, creating == nil, selectingBatch == nil,
              let snapshot = currentSnapshot, snapshot.pending == nil, failure == nil,
              running == nil, acknowledgedLookup == nil, !workspace.cloudFavoritesWriting else { return nil }
        return tagIndexScope
    }

    var body: some View {
        Group {
            if active { cloudList }
            else { ContentUnavailableView("微信收藏暂不可用", systemImage: "lock") }
        }
        .navigationTitle("收藏")
        .onAppear { libraryVisible = true }
        .task(id: entrySyncScope) {
            guard !Task.isCancelled, entryReads.claim(entrySyncScope) else { return }
            startSync(limit: nil, affectedTagIDs: nil)
        }
        .onChange(of: cacheAccount, initial: true) { _, current in
            running?.cancel()
            snapshot = nil
            query = ""; tagFilter = nil; searchOptions = .init(); searchOptionsRequest = nil
            syncIncomplete = false; syncWasStopped = false; failure = nil
            restartSyncPrompt = nil
            metadataWasStopped = false
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
            confirmedSaveLookup = nil
            creating = nil; reviewAlert = false
            if current != nil { recoverCache() }
        }
        .onChange(of: tagIndexScope) { _, current in
            running?.cancel()
            restartSyncPrompt = nil
            deferredTagTargets.removeAll()
            metadataWasStopped = false
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
            confirmedSaveLookup = nil
            cancelBatch()
            if let current, currentSnapshot?.account == current.account { recoverCache() }
        }
        .onChange(of: acknowledgedLookupTarget) { _, _ in cancelAcknowledgedLookup() }
        .onChange(of: search) {
            batchSelection.removeAll()
        }
        .onChange(of: currentSnapshot?.updated) {
            if selectingBatch != nil { batchSelection.removeAll() }
        }
        .onDisappear {
            libraryVisible = false
            running?.cancel()
            cancelBatch()
            cancelAcknowledgedLookup()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("文字") { creating = .text }.disabled(!canWrite)
                    Button("网页") { creating = .link }.disabled(!canWrite)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建微信收藏")
                .disabled(!active)
            }
        }
        .confirmationDialog(
            "从头核对微信云端收藏？",
            isPresented: Binding(get: { restartSyncPrompt != nil }, set: { if !$0 { restartSyncPrompt = nil } }),
            titleVisibility: .visible, presenting: restartSyncPrompt
        ) { requested in
            Button("从头核对") {
                guard canRestartSync, tagIndexScope == requested else { return }
                startSync(limit: nil, affectedTagIDs: nil, startingFresh: true)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("重新从微信读取收藏，不删除现有列表，不会重新提交任何写入。可能需要更多流量和时间。")
        }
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
                } else if canRestartSync {
                    Button {
                        restartSyncPrompt = tagIndexScope
                    } label: {
                        Label("从头核对云端收藏", systemImage: "arrow.counterclockwise")
                    }
                }
                if let progress = currentMetadataProgress {
                    ProgressView(value: Double(progress.processed), total: Double(progress.total)) {
                        Text("正在补全标签和收藏日期")
                    } currentValueLabel: {
                        Text("已处理 \(progress.processed) / \(progress.total) 项")
                    }
                    Button(role: .cancel, action: stopTagIndex) {
                        Label(progress.stopping ? "正在停止补全…" : "停止补全", systemImage: "stop.circle")
                    }
                    .disabled(progress.stopping)
                } else if let current = currentSnapshot, current.offeredMetadataTargets.count > 0 {
                    Button { startTagIndex() } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(metadataWasStopped ? "继续补全标签和收藏日期" : "补全标签和收藏日期")
                                Text("\(current.offeredMetadataTargets.count) 项待核对")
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
                        else { Label("查询并核对收藏", systemImage: "magnifyingglass") }
                    }
                    .disabled(running != nil || acknowledgedLookup != nil || workspace.cloudFavoritesWriting)
                    if let result = acknowledgedLookupResult, result.target == target {
                        LabeledContent("微信返回的收藏编号", value: String(target.id))
                        Text(result.message).font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let confirmed = confirmedSaveLookup, confirmed.scope == tagIndexScope {
                    Label("已核对微信收藏 \(confirmed.id) 的保存内容", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                if workspace.phase != .connected {
                    Label("微信连接恢复后可同步", systemImage: "wifi.slash").foregroundStyle(.secondary)
                }
                if let failure {
                    switch failure {
                    case .cache: Label("无法读取这台设备上的云端收藏缓存。", systemImage: "exclamationmark.circle")
                    case .sync: Label("同步未完成，已保留上次成功读取的收藏。", systemImage: "exclamationmark.circle")
                    case .tagIndex:
                        Label("部分标签或收藏日期未能核对。可重新补全，或先同步微信收藏。",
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
                Text("搜索已同步的文字和网页收藏，可匹配标题、摘要和标签。")
            }
            if let current = currentSnapshot, current.updated != nil {
                savedRows(current)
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
        for record in current.offeredFavorites {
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

    @ViewBuilder private func savedRows(_ current: CloudFavoritesCache.Snapshot) -> some View {
        let favorites = current.offeredFavorites
        let account = workspace.account
        let filter = search
        let scoped = favorites.filter(filter.matchesScope)
        let visible = favorites.filter(filter.matches)
        let filtering = filter.isFiltering
        let partialInventory = current.more || syncIncomplete
        let partialTags = filter.searchesTags && scoped.contains { $0.tags == nil }
        let unknownDates = filter.dateRange == nil ? 0 : favorites.lazy.filter(filter.hasUnknownDate).count
        let partial = partialInventory || partialTags || unknownDates > 0
        let tagChoices = CloudFavorite.tagChoices(in: scoped)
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
        if visible.isEmpty {
            if filtering {
                ContentUnavailableView(partial ? "已读取的内容中没有匹配" : "没有匹配的收藏",
                                       systemImage: "magnifyingglass")
            } else {
                ContentUnavailableView(partialInventory ? "已保存的分页中暂无收藏" : "暂无文字或网页收藏",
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
        if unknownDates > 0 {
            Text("\(unknownDates) 项没有可用的收藏日期，未纳入日期筛选。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func favoriteNavigationLink(_ item: CloudFavorite, account: String) -> some View {
        NavigationLink {
            favoriteDetail(item, account: account)
        } label: { favoriteRowLabel(item) }
    }

    @ViewBuilder private func favoriteDetail(_ item: CloudFavorite, account: String) -> some View {
        if active && workspace.account == account && item.kind?.isOffered == true {
            CloudFavoriteDetail(workspace: workspace, inbox: inbox, item: item,
                                permitsWrite: { canWrite }, submit: submit)
        } else {
            ContentUnavailableView("微信收藏暂不可用", systemImage: "lock")
        }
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
        item.kind?.isOffered == true && search.matches(item)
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
        try await submitReceipt(command).outcome
    }

    private func submitReceipt(_ command: CloudFavoriteCommand) async throws -> CloudFavoriteReceipt {
        guard canWrite, let scope = tagIndexScope else { return .init(outcome: .notSubmitted, id: nil) }
        let requestedDelete: CloudFavoriteDeleteBatch.Target?
        if case .delete(let id, let sequence) = command {
            requestedDelete = .init(id: id, sequence: sequence)
            lastSyncedDelete = nil
            lastSyncedBatchDeletes.removeAll()
        } else {
            requestedDelete = nil
        }
        let result = try await workspace.writeCloudFavoriteReceipt(command, in: inbox)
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
        do { snapshot = try CloudFavoritesCache(account: account).load(); failure = nil }
        catch { snapshot = nil; failure = .cache }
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
        confirmedSaveLookup = nil
        acknowledgedLookup = Task { @MainActor in
            defer {
                if acknowledgedLookupToken == token {
                    acknowledgedLookup = nil
                    acknowledgedLookupToken = nil
                }
            }
            guard !Task.isCancelled, acknowledgedLookupToken == token, acknowledgedLookupTarget == target,
                  (try? activeCache.load().pending) == target.review else { return }
            let record = try? await workspace.readCloudFavorite(
                target.id, verifyingFavoriteSave: target.review.operation, in: inbox
            )
            guard !Task.isCancelled, acknowledgedLookupToken == token, acknowledgedLookupTarget == target,
                  (try? activeCache.load().pending) == target.review else { return }
            // Only the same live native session can compare this detail
            // against the exact acknowledged content and any upload receipts.
            if let record {
                do {
                    if try activeCache.confirmFavoriteSaveReadback(target.review, record: record) {
                        confirmedSaveLookup = target
                        recoverCache()
                        return
                    }
                } catch {
                    recoverCache()
                    return
                }
            }
            acknowledgedLookupResult = .init(target: target, deleted: record?.id == target.id ? record?.deleted : nil)
        }
    }

    private func startTagIndex(only ids: Set<UInt32>? = nil) {
        guard let scope = tagIndexScope, running == nil, acknowledgedLookup == nil, !workspace.cloudFavoritesWriting,
              let initial = currentSnapshot, initial.offeredMetadataTargets.count > 0,
              failure != .cache, failure != .full else { return }
        let available = initial.offeredMetadataTargets.filter { ids?.contains($0.id) ?? true }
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
        _ = entryReads.claim(tagIndexScope)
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

    private func startSync(limit: Int?, affectedTagIDs: Set<UInt32>?, startingFresh: Bool = false) {
        guard let scope = tagIndexScope, running == nil, acknowledgedLookup == nil, !workspace.cloudFavoritesWriting,
              currentSnapshot != nil, failure != .cache, failure != .full else { return }
        let activeCache = CloudFavoritesCache(account: scope.account)
        let initial: CloudFavoritesCache.Snapshot
        do { initial = try activeCache.load() }
        catch { snapshot = nil; failure = .cache; return }
        guard !startingFresh || !initial.key.isEmpty else { return }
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
                    let isFreshFirstPage = startingFresh && savedPages == 0
                    let page = try await workspace.readCloudFavorites(cursor: isFreshFirstPage ? "" : before.key,
                                                                      account: scope.account,
                                                                      generation: scope.generation, lease: scope.lease,
                                                                      in: inbox)
                    guard !Task.isCancelled, tagIndexScope == scope, !workspace.cloudFavoritesWriting else { return }
                    let pendingDelete = before.pending?.singleDeleteTarget
                    let pendingBatchDelete = before.pending?.batchDeleteSyncTargets
                    before = try isFreshFirstPage ? activeCache.restartSync(with: page, against: before) :
                        activeCache.apply(page, against: before)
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
    let permitsWrite: () -> Bool
    let submit: (CloudFavoriteCommand) async throws -> CloudFavoriteOutcome
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var reviewedURL: URL?
    @State private var showingURL = false
    @State private var record: CloudFavoriteRecord?
    @State private var failed = false
    @State private var editingTags = false
    @State private var editingText = false
    @State private var editingLink = false
    @State private var confirmDelete = false
    @State private var message: CloudFavoriteOutcome?
    @State private var submitting = false
    private var active: Bool { scene == .active && workspace.displayedFavoritesInbox === inbox }
    private var canRead: Bool { active && workspace.phase == .connected }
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
            if !allowed { showingURL = false; reviewedURL = nil; record = nil }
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
                    if !body.isEmpty { Text(verbatim: body).textSelection(.enabled) }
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
                if item.type == 5, let rich = record?.rich { richSections(rich) }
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
    }

    private func refresh() async {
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
                Text("内容尚未核实。可在「收藏」点「查询并核对收藏」；这不会重新保存。")
            } else if receipt.inlineSaveIssue == .registrationUnconfirmed {
                Text("未能核实微信是否收到这次保存。请先在官方微信核对，不要重复提交。")
            } else {
                Text("保存结果待确认。请先在官方微信核对，不要重复提交。")
            }
        }
        if let code = receipt.saveRejectionCode {
            CloudFavoriteRejectionCodeRow(code: code)
        }
    }
}

/// A signed numeric result only; never includes account or content data.
struct CloudFavoriteRejectionCodeRow: View {
    let code: Int32
    let title: LocalizedStringKey

    init(code: Int32, title: LocalizedStringKey = "微信返回码") {
        self.code = code
        self.title = title
    }

    var body: some View {
        LabeledContent(title) {
            Text(verbatim: String(code)).monospacedDigit().textSelection(.enabled)
        }
        .font(.footnote)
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
