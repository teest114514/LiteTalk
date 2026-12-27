import ChatCore
import WeChatTransport
import CoreGraphics
import Foundation
import Network
#if os(iOS)
import AVFoundation
import AVKit
import ImageIO
import UIKit
import UserNotifications
#endif

@MainActor
final class SharedDecodedMediaCache {
    static let shared = SharedDecodedMediaCache()
    private final class PictureBox: NSObject {
        let presentation: PicturePresentation
        init(_ presentation: PicturePresentation) { self.presentation = presentation }
    }
    private final class ImageBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }
    private let pictures: NSCache<NSString, PictureBox> = {
        let c = NSCache<NSString, PictureBox>()
        c.totalCostLimit = 96 * 1024 * 1024
        return c
    }()
    private let posters: NSCache<NSString, ImageBox> = {
        let c = NSCache<NSString, ImageBox>()
        c.countLimit = 128
        return c
    }()
    func picture(account: String, variant: String, digest: String?) -> PicturePresentation? {
        guard let digest, !digest.isEmpty else { return nil }
        return pictures.object(forKey: "\(account)|\(variant)|\(digest)" as NSString)?.presentation
    }
    func storePicture(_ presentation: PicturePresentation, account: String, variant: String, digest: String?) {
        guard let digest, !digest.isEmpty else { return }
        let cost = presentation.images.reduce(0) { $0 + $1.width * $1.height * 4 }
        pictures.setObject(PictureBox(presentation), forKey: "\(account)|\(variant)|\(digest)" as NSString, cost: max(1, cost))
    }
    func poster(account: String, digest: String?) -> CGImage? {
        guard let digest, !digest.isEmpty else { return nil }
        return posters.object(forKey: "\(account)|video-poster|\(digest)" as NSString)?.image
    }
    func storePoster(_ image: CGImage, account: String, digest: String?) {
        guard let digest, !digest.isEmpty else { return }
        posters.setObject(ImageBox(image), forKey: "\(account)|video-poster|\(digest)" as NSString)
    }
    func clearAll() {
        pictures.removeAllObjects()
        posters.removeAllObjects()
    }
}

#if os(iOS)
struct MediaStillCache {
    private var order: [MessageKey] = []
    private var byKey: [MessageKey: (packet: Data, image: CGImage)] = [:]

    func image(for key: MessageKey, packet: Data) -> CGImage? {
        guard let hit = byKey[key], hit.packet == packet else { return nil }
        return hit.image
    }

    mutating func touch(_ key: MessageKey) {
        guard byKey[key] != nil else { return }
        order.removeAll { $0 == key }
        order.append(key)
    }

    mutating func set(_ image: CGImage, for key: MessageKey, packet: Data) {
        if byKey[key] != nil {
            order.removeAll { $0 == key }
        } else if order.count >= MediaDownloadPolicy.maxCacheItems {
            let evicted = order.removeFirst()
            byKey.removeValue(forKey: evicted)
        }
        order.append(key)
        byKey[key] = (packet, image)
    }

    mutating func removeAll() {
        order.removeAll()
        byKey.removeAll()
    }

    mutating func removeAll(threadID: String) {
        order.removeAll { key in
            if key.threadID == threadID {
                byKey.removeValue(forKey: key)
                return true
            }
            return false
        }
    }
}
#endif

enum AutomaticMediaDownlink {
    @TaskLocal static var signal: FileTransferSignal?
}

extension NativeWorkspace {
    func canManageLocalStorage(in store: DemoStore) -> Bool {
        phase == .connected && appInForeground && link != nil && inbox === store && store.hasOpenLiveInbox
    }

    var automaticMediaCachedCount: Int { automaticMediaCache.entries.count }

    @discardableResult
    func clearAutomaticMedia(in store: DemoStore, category: DownloadCacheCategory? = nil) async -> Bool {
        guard canManageLocalStorage(in: store), !syncing else { return false }
        let owner = account, request = lease
        await yieldAutomaticMedia()
        guard canManageLocalStorage(in: store), request == lease else { return false }
        do {
            if category == nil {
                try await store.clearMediaArrivals()
            } else if let mask = category?.arrivalMask, mask != 0 {
                try await store.clearMediaArrivals(mask: mask)
            }
        } catch {
            if canManageLocalStorage(in: store), lease == request { pauseMediaQueueAfterStorageFailure() }
            return false
        }
        guard canManageLocalStorage(in: store), lease == request else { return false }
        resetAutomaticMedia()
        if category == nil || category == .forwarded {
            ForwardedMediaCache.shared.clear(account: account)
        }
        if category == nil || category == .stickers {
            StickerTileLoader.shared.clearMemory()
        }
        downloadQueueRevision = UUID()
        verifiedStickerCacheRevision = UUID()
        let cleared = await AccountMediaCache.shared.clear(account: owner, preserving: store.retainedSentMediaSlots(),
                                                            category: category)
        guard canManageLocalStorage(in: store), lease == request else { return false }
        store.invalidateSentMediaPreviews()
        guard category == nil || category == .stickers else { return cleared }
        do {
            try VerifiedStickerCache.appCache(account: owner).clear()
            return cleared
        } catch { return false }
    }

    func clearWebAndNetworkCache() async -> Bool {
        URLCache.shared.removeAllCachedResponses()
        #if os(iOS)
        MusicArtworkCache.shared.clear()
        #endif
        #if canImport(WebKit)
        await WeChatWebPolicy.clearAccountWebsiteData(for: account)
        #endif
        return true
    }

    func clearLocalCache(_ category: DownloadCacheCategory, in store: DemoStore) async -> Bool {
        guard canManageLocalStorage(in: store), !cleaningLocalStorage, !syncing else { return false }
        cleaningLocalStorage = true
        defer { cleaningLocalStorage = false; receptionWake?.signal() }
        switch category {
        case .channels:
            #if os(iOS)
            channelsCoverCache.invalidate { _ in true }
            avatarEpoch = UUID()
            #endif
            return await clearAutomaticMedia(in: store, category: .channels)
        case .avatars:
            #if os(iOS)
            avatarCache.invalidate { _ in true }
            channelsCoverCache.invalidate { _ in true }
            avatarEpoch = UUID()
            return avatarDiskCache.map { LocalMediaStorage.removeRoot($0.directory) } ?? false
            #else
            return false
            #endif
        case .temporary:
            #if os(iOS)
            return LocalMediaStorage.clearAbandoned()
            #else
            return false
            #endif
        case .miniPrograms:
            return await clearMiniProgramCache()
        case .web:
            return await clearWebAndNetworkCache()
        default:
            return await clearAutomaticMedia(in: store, category: category)
        }
    }

    func changeMediaCacheLimit(_ bytes: UInt64, in store: DemoStore) async -> Bool {
        guard canManageLocalStorage(in: store), !cleaningLocalStorage else { return false }
        let owner = account, request = lease
        do {
            try await AccountMediaCache.shared.setCacheLimit(bytes, account: owner, preserving: store.retainedSentMediaSlots())
            return canManageLocalStorage(in: store) && lease == request
        } catch { return false }
    }

    func clearKeptMedia(in store: DemoStore) async -> Bool {
        guard canManageLocalStorage(in: store), !cleaningLocalStorage else { return false }
        let owner = account, request = lease
        cleaningLocalStorage = true
        defer { cleaningLocalStorage = false; receptionWake?.signal() }
        do {
            try await AccountMediaCache.shared.clearKept(account: owner)
            return canManageLocalStorage(in: store) && lease == request
        } catch { return false }
    }

    private func keepableOriginal(_ staging: AttachmentStaging, key: MessageKey, kind: LocalMediaStatus.Variant,
                                  quoted: Bool, in store: DemoStore) -> AccountMediaCache.VerifiedOriginal? {
        guard canManageLocalStorage(in: store), !cleaningLocalStorage,
              store.canViewLocalThread(key.threadID), !store.isRecalled(key),
              let original = staging.keepableOriginal else { return nil }
        let slot: AccountMediaCache.Slot?
        switch kind {
        case .file where !quoted:
            slot = store.file(for: key)?.protectedPacket.map { accountMediaSlot(key, "file", $0) }
        case .originalImage:
            let image = quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
            slot = image?.protectedPacket.map { accountMediaSlot(key, "picture-source-original", $0, quoted: quoted) }
        case .originalVideo where !quoted:
            slot = store.video(for: key)?.protectedPacket.map { accountMediaSlot(key, "video-original", $0) }
        default: return nil
        }
        return original.slot == slot ? original : nil
    }

    func isOriginalKept(_ staging: AttachmentStaging, key: MessageKey, kind: LocalMediaStatus.Variant,
                        quoted: Bool, in store: DemoStore) async -> Bool? {
        guard let original = keepableOriginal(staging, key: key, kind: kind, quoted: quoted, in: store) else { return nil }
        let request = lease
        let kept = await AccountMediaCache.shared.isKept(original)
        return lease == request && canManageLocalStorage(in: store) ? kept : nil
    }

    func setOriginalKept(_ keep: Bool, staging: AttachmentStaging, url: URL, key: MessageKey,
                         kind: LocalMediaStatus.Variant, quoted: Bool, in store: DemoStore) async -> Bool {
        guard let original = keepableOriginal(staging, key: key, kind: kind, quoted: quoted, in: store) else { return false }
        let request = lease
        do {
            try await AccountMediaCache.shared.setKept(keep, original: original, staging: staging, url: url)
            return lease == request && canManageLocalStorage(in: store)
        } catch { return false }
    }

    struct LocalStorageUsage {
        let inbox: LocalStorageFootprint?
        let migrationCopy: LocalStorageFootprint?
        let media: LocalStorageFootprint?
        let stickers: LocalStorageFootprint?
        let avatars: LocalStorageFootprint?
        let miniPrograms: LocalStorageFootprint?
        let webCache: LocalStorageFootprint?
        let abandoned: LocalStorageFootprint?
        let packs: LocalStorageFootprint?
        let mediaByCategory: [DownloadCacheCategory: UInt64]
        let kept: LocalStorageFootprint?
        let cacheLimit: UInt64
    }

    func localStorageUsage(in store: DemoStore) async -> LocalStorageUsage? {
        guard canManageLocalStorage(in: store) else { return nil }
        let owner = account, request = lease
        let database = try? SQLiteInbox.appSupport(for: owner)
        #if os(iOS)
        let avatarRoot = avatarDiskCache?.directory
        #else
        let avatarRoot: URL? = nil
        #endif
        let stickerCache = try? VerifiedStickerCache.appCache(account: owner)
        let stickerRoots = [stickerCache?.root, stickerCache?.legacyRoot].compactMap { $0 }
        let packRoot = try? StickerPackCache.appCache(account: owner).root
        let mediaRoot = await AccountMediaCache.shared.storageDirectory(account: owner)
        let persistentMediaRoot = await AccountMediaCache.shared.persistentStorageDirectory(account: owner)
        let mediaRoots = [mediaRoot, persistentMediaRoot].compactMap { $0 }
        let categories = await AccountMediaCache.shared.categoryBytes(account: owner)
        let keptRoot = await AccountMediaCache.shared.keptStorageDirectory(account: owner)
        let cacheLimit = await AccountMediaCache.shared.cacheLimit(account: owner)
        let miniProgramRoots = [
            miniProgramCacheDirectoryURL(create: false),
            miniProgramMediaCacheDirectoryURL(),
            miniProgramDataDirectoryURL()
        ].compactMap { $0 }
        let urlCacheRoot = Bundle.main.bundleIdentifier.flatMap { bundleID in
            try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                         appropriateFor: nil, create: false)
                .appendingPathComponent(bundleID, isDirectory: true)
        }
        let urlCacheDiskBytes = Int64(URLCache.shared.currentDiskUsage)
        guard !Task.isCancelled, lease == request, canManageLocalStorage(in: store) else { return nil }
        let scan = Task.detached(priority: .utility) {
            func mergeFootprints(_ roots: [URL]) -> LocalStorageFootprint? {
                var total = LocalStorageFootprint()
                var any = false
                for root in roots {
                    if let footprint = LocalStorageFootprint.read(at: root) {
                        total.merge(footprint)
                        any = true
                    }
                }
                return any ? total : nil
            }
            #if os(iOS)
            let scratch: LocalStorageFootprint? = LocalMediaStorage.abandonedUsage()
            #else
            let scratch: LocalStorageFootprint? = nil
            #endif
            var webCache = urlCacheRoot.flatMap { LocalStorageFootprint.read(at: $0) }
            if urlCacheDiskBytes > 0 && (webCache?.logicalBytes ?? 0) == 0 {
                webCache = LocalStorageFootprint.estimated(bytes: urlCacheDiskBytes)
            }
            return LocalStorageUsage(inbox: database?.footprint(),
                                     migrationCopy: database?.retainedLegacyFootprint(),
                                     media: mergeFootprints(mediaRoots),
                                     stickers: mergeFootprints(stickerRoots),
                                     avatars: avatarRoot.flatMap { LocalStorageFootprint.read(at: $0) },
                                     miniPrograms: mergeFootprints(miniProgramRoots),
                                     webCache: webCache,
                                     abandoned: scratch, packs: packRoot.flatMap { LocalStorageFootprint.read(at: $0) },
                                     mediaByCategory: categories,
                                     kept: keptRoot.flatMap { LocalStorageFootprint.read(at: $0) }, cacheLimit: cacheLimit)
        }
        let usage = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        return !Task.isCancelled && lease == request && canManageLocalStorage(in: store) ? usage : nil
    }

    var completedLocalDownloadCount: Int { manualDownloadJournal.recentRows.count }

    func clearAllLocalCaches(in store: DemoStore) async -> [String] {
        guard canManageLocalStorage(in: store), !cleaningLocalStorage, !syncing else { return ["当前账户不可用、正在同步或清理"] }
        cleaningLocalStorage = true
        defer { cleaningLocalStorage = false; receptionWake?.signal() }
        var issues: [String] = []
        if !(await clearAutomaticMedia(in: store)) { issues.append("媒体或表情") }
        guard canManageLocalStorage(in: store) else { return issues + ["账户已切换，未继续清理"] }
        #if os(iOS)
        avatarCache.invalidate { _ in true }
        channelsCoverCache.invalidate { _ in true }
        avatarEpoch = UUID()
        if let root = avatarDiskCache?.directory {
            if !LocalMediaStorage.removeRoot(root) { issues.append("头像") }
        } else { issues.append("头像") }
        if !LocalMediaStorage.clearAbandoned() { issues.append("遗留临时文件") }
        #endif
        switch clearDownloadedStickerPacks(in: store) {
        case .cleared: break
        case .busy: issues.append("表情包正在处理")
        case .unavailable, .incomplete: issues.append("表情包")
        }
        if !(await clearMiniProgramCache()) { issues.append("小程序缓存") }
        if !(await clearWebAndNetworkCache()) { issues.append("网页与网络缓存") }
        manualDownloadJournal.clearCompleted()
        return issues
    }

    func localStickerPackUsage(in store: DemoStore) -> StickerPackCache.Usage? {
        guard canManageLocalStorage(in: store) else { return nil }
        return try? StickerPackCache.appCache(account: account).usage(keeping: pendingStickerArchives())
    }

    enum PackCacheClearResult { case cleared(Int), busy, incomplete, unavailable }

    func clearDownloadedStickerPacks(in store: DemoStore) -> PackCacheClearResult {
        guard canManageLocalStorage(in: store) else { return .unavailable }
        guard !libraryMutationRunning else { return .busy }
        do {
            return .cleared(try StickerPackCache.appCache(account: account)
                .clearDownloadedPacks(keeping: pendingStickerArchives()))
        } catch {
            return .incomplete
        }
    }

    private func pendingStickerArchives() throws -> [String] {
        try stickerJournal().records.compactMap {
            if case .archive(let pack) = $0.edit { return pack }
            return nil
        }
    }

    var mediaPolicy: MediaDownloadPolicy { inbox?.mediaDownloadPolicy ?? .init() }

    @discardableResult
    func changeMediaPolicy(_ policy: MediaDownloadPolicy) -> Bool {
        guard phase == .connected, let inbox, inbox.saveMediaDownloadPolicy(policy) else { return false }
        resetAutomaticMedia()
        stopMediaMonitor()
        setupMediaMonitor()
        return true
    }

    func cancelAutomaticMedia(discardDurable: Bool = true) {
        downloadQueueRevision = UUID()
        automaticMediaQueue.clearPending()
        automaticMediaWaiting = 0
        mediaResumeWake?.task.cancel()
        mediaResumeWake = nil
        for task in automaticMediaTasks.values { task.cancel() }
        if discardDurable, let inbox, inbox.usesIndexedHistory {
            let active = Array(automaticMediaTasks.values)
            mediaClearingPending = true
            Task { [weak self] in
                for work in active { await work.value }
                guard let self, self.inbox === inbox else { return }
                do {
                    try await inbox.clearMediaArrivals()
                    if self.inbox === inbox { self.downloadQueueRevision = UUID() }
                } catch {
                    if self.inbox === inbox { self.pauseMediaQueueAfterStorageFailure() }
                }
                if self.inbox === inbox { self.mediaClearingPending = false }
            }
        }
    }

    func setupMediaMonitor() {
        guard appInForeground, phase == .connected, mediaPolicy.visiblePolicy.mode != .off else {
            stopMediaMonitor()
            return
        }
        guard mediaMonitor == nil else { return }
        let token = UUID()
        mediaMonitorToken = token
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let state = MediaDownloadNetwork(available: path.status == .satisfied,
                wifi: path.usesInterfaceType(.wifi), cellular: path.usesInterfaceType(.cellular),
                expensive: path.isExpensive, constrained: path.isConstrained)
            Task { @MainActor [weak self] in
                guard let self, self.mediaMonitorToken == token else { return }
                self.mediaNetwork = state
                if !self.mediaPolicy.visiblePolicy.allows(state, foreground: self.appInForeground) {
                    for task in self.automaticMediaTasks.values { task.cancel() }
                } else {
                    self.startAutomaticMediaIfAllowed()
                }
            }
        }
        mediaMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "xiaomei.media-network"))
    }

    func stopMediaMonitor() {
        mediaMonitorToken = UUID()
        mediaMonitor?.cancel()
        mediaMonitor = nil
        mediaNetwork = .init()
    }

    func resetAutomaticMedia() {
        mediaScanAfter = nil
        mediaSelectionTurn = 0
        mediaQueueReadRetries = 0
        cancelAutomaticMedia(discardDurable: false)
        mediaClearingPending = false
        automaticMediaToken = UUID()
        automaticMediaQueue = .init()
        automaticMediaCache = .init()
        #if os(iOS)
        mediaStills.removeAll()
        #endif
        SharedDecodedMediaCache.shared.clearAll()
        InlineStickerFramesCache.shared.clearAll()
        automaticMediaCachedBytes = 0
        automaticMediaActivity = .init()
        automaticBusyRetries.removeAll()
        for task in inFlightStickers.values { task.cancel() }
        inFlightStickers.removeAll()
        for task in inFlightPreviews.values { task.cancel() }
        inFlightPreviews.removeAll()
    }

    func pauseAutomaticMediaForBackground() {
        mediaScanAfter = nil
        mediaSelectionTurn = 0
        mediaQueueReadRetries = 0
        nextAutomaticMediaAfter = nil
        cancelAutomaticMedia(discardDurable: false)
        mediaClearingPending = false
        automaticMediaToken = UUID()
        automaticMediaQueue = .init()
        automaticMediaActivity = .init()
        automaticBusyRetries.removeAll()
        for task in inFlightStickers.values { task.cancel() }
        inFlightStickers.removeAll()
        for task in inFlightPreviews.values { task.cancel() }
        inFlightPreviews.removeAll()
    }

    func yieldAutomaticMedia(prefer slot: AutomaticMediaItem.Slot? = nil) async {
        nextAutomaticMediaAfter = ContinuousClock.now.advanced(by: .seconds(2))
        let active = Array(automaticMediaTasks.values)
        guard !active.isEmpty else { return }
        if slot.map({ !automaticMediaActivity.isActive($0) }) ?? true {
            for work in active { work.cancel() }
        }
        for work in active { await work.value }
        nextAutomaticMediaAfter = ContinuousClock.now.advanced(by: .seconds(2))
    }

    var pausesAutomaticMediaForCall: Bool {
        voiceDisplay != nil || decliningCall != nil || incomingCallNotice != nil || incomingConference != nil
    }

    func mediaCallStateChanged() {
        if pausesAutomaticMediaForCall {
            for task in automaticMediaTasks.values { task.cancel() }
            mediaResumeWake?.task.cancel()
            mediaResumeWake = nil
        } else {
            receptionWake?.signal()
            startAutomaticMediaIfAllowed()
        }
    }

    func pauseMediaQueueAfterStorageFailure() {
        mediaQueueBlockedAccount = account
        automaticMediaQueueIssue = AppLanguage.text("无法保存下载进度，自动下载已暂停。")
        mediaResumeWake?.task.cancel()
        mediaResumeWake = nil
    }

    func retryAutomaticMediaQueue() {
        guard mediaQueueBlockedAccount == account else { return }
        mediaQueueBlockedAccount = nil
        automaticMediaQueueIssue = nil
        mediaQueueReadRetries = 0
        startAutomaticMediaIfAllowed()
    }

    private func stillOffers(_ item: AutomaticMediaItem, inbox: DemoStore, cachedOnly: Bool = false) -> Bool {
        switch item.offer {
        case .file(let file): inbox.file(for: item.key, cachedOnly: cachedOnly) == file
        case .original(let picture, _), .preview(let picture, _, _): inbox.picture(for: item.key, cachedOnly: cachedOnly) == picture
        case .movie(let movie, _), .moviePoster(let movie, _): inbox.video(for: item.key, cachedOnly: cachedOnly) == movie
        case .voice(let voice, _): inbox.voice(for: item.key, cachedOnly: cachedOnly) == voice
        case .sticker(let sticker, _, _), .stickerThumbnail(let sticker, _): inbox.sticker(for: item.key, cachedOnly: cachedOnly) == sticker
        }
    }

    struct TrackedDownload {
        let token: LocalDownloadJournal.Token
        let lease: UUID
        let tracker: Task<Void, Never>?
    }

    func trackDownload(_ subject: LocalDownloadTask.Subject, staging: AttachmentStaging? = nil)
        -> TrackedDownload? {
        guard phase == .connected, appInForeground,
              let token = manualDownloadJournal.begin(subject, size: staging?.boundary) else { return nil }
        let request = lease
        let tracker: Task<Void, Never>?
        if let staging, case .exact(let total) = staging.boundary {
            tracker = Task { [weak self] in
                var last: UInt64 = 0
                while !Task.isCancelled, let self, self.lease == request, self.phase == .connected {
                    let bytes = staging.currentBytes
                    if bytes > last {
                        self.manualDownloadJournal.progress(token, bytes: bytes)
                        last = bytes
                    }
                    if bytes >= total { return }
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
            }
        } else { tracker = nil }
        return .init(token: token, lease: request, tracker: tracker)
    }

    func finishDownload(_ work: TrackedDownload?, completed: Bool) {
        guard let work else { return }
        work.tracker?.cancel()
        guard work.lease == lease, phase == .connected else { return }
        manualDownloadJournal.finish(work.token, outcome: completed ? .verified : Task.isCancelled ? .cancelled : .unavailable)
    }

    private func recordDownloadFailure(_ error: any Error, work: TrackedDownload?) {
        guard let work, work.lease == lease, phase == .connected, appInForeground, !Task.isCancelled else { return }
        manualDownloadJournal.annotate(work.token, .init(.init(work.token.subject), error: error))
    }

    private func observeDownloadFailure<T>(_ work: TrackedDownload?, _ run: () async throws -> T) async rethrows -> T {
        do { return try await run() }
        catch { recordDownloadFailure(error, work: work); throw error }
    }

    private func mediaRejection(_ reply: NativeReply, work: TrackedDownload?) -> DownloadDiagnostic.Failure {
        let error = DownloadDiagnostic.Failure.bridge(reply.error)
        recordDownloadFailure(error, work: work)
        return error
    }

    func localDownloadTasks(for store: DemoStore, pending: [LocalDownloadTask] = []) -> [LocalDownloadTask] {
        guard phase == .connected, appInForeground, inbox === store else { return [] }
        let threads = Set(store.localArchiveThreads().map(\.id))
        var projected = manualDownloadJournal.activeRows
        for record in automaticMediaActivity.activeRows {
            projected.append(.init(id: .media(record.id), phase: .automatic(record.phase), date: nil))
        }
        for entry in automaticMediaCache.entries.reversed() where stillOffers(entry.item, inbox: store) &&
            entry.copy.matches(entry.item.offer) {
            projected.append(.init(id: .media(entry.item.slot), phase: .cached, date: nil))
        }
        projected += automaticMediaActivity.issues.map {
            .init(id: .media($0.id), phase: .automatic($0.phase), date: nil, diagnostic: $0.diagnostic)
        }
        projected += pending
        projected += automaticMediaQueue.items.filter { stillOffers($0, inbox: store) }.map {
            .init(id: .media($0.slot), phase: $0.minimumBytes <= mediaSessionBudget ? .queued : .limited, date: nil)
        }
        projected += manualDownloadJournal.recentRows
        var seen = Set<LocalDownloadTask.Subject>()
        return projected.filter { row in
            if let key = row.id.key {
                guard threads.contains(key.threadID), !store.isRecalled(key) else { return false }
                if row.id.quoted {
                    guard let variant = row.id.mcpVariant,
                          store.quotedMedia(for: key)?.mediaVariants.contains(variant) == true else { return false }
                }
            }
            return seen.insert(row.id).inserted
        }
    }

    func localMediaObservation(_ row: ChatMessage, inbox: DemoStore) -> LocalMediaStatus.Observation {
        guard self.inbox === inbox, phase == .connected, appInForeground,
              inbox.isLocalReadRecord(row) else { return .init() }
        var observation = LocalMediaStatus.Observation()
        let key = row.key
        observation.originalAvailable = row.attachedImage != nil && originalPictureOffer(key) != nil
        #if os(iOS)
        if row.attachedLink?.kind == .channels, let cover = channelsCoverRequest(key, in: inbox) {
            observation.channelsCoverAvailable = true
            if channelsCoverCache.get(cover, at: .now)?.value?.image?.cgImage != nil {
                observation.ready.insert(.channelsCover)
            }
        }
        #endif
        for entry in automaticMediaCache.entries where entry.item.key == key &&
            stillOffers(entry.item, inbox: inbox) && entry.copy.matches(entry.item.offer) {
            if let variant = LocalMediaStatus.Variant(entry.item.slot.kind) { observation.ready.insert(variant) }
        }
        if automaticMediaWaiting > 0 {
            for item in automaticMediaQueue.items where item.key == key && stillOffers(item, inbox: inbox) {
                if let variant = LocalMediaStatus.Variant(item.slot.kind) { observation.queued.insert(variant) }
            }
        }
        for entry in automaticMediaActivity.rows(for: key, matching: { stillOffers($0, inbox: inbox) }) {
            guard let variant = LocalMediaStatus.Variant(entry.id.kind) else { continue }
            if observation.activity[variant] == nil { observation.activity[variant] = entry.phase }
        }
        return observation
    }

    #if os(iOS)
    func reviewDownloadRetry(_ row: LocalDownloadTask, store: DemoStore, pending: [LocalDownloadTask] = []) -> LocalDownloadRetry? {
        guard row.phase.retryable || row.phase == .queued, let scope = foregroundInboxScope(store: store),
              localDownloadTasks(for: store, pending: pending).contains(row) else { return nil }
        let originalOffered = row.id.mcpVariant == .originalImage &&
            row.id.key.flatMap { originalPictureOffer($0, quoted: row.id.quoted) } != nil
        return .init(task: row, lease: scope, store: store, originalOffered: originalOffered)
    }

    func permitsDownloadRetry(_ review: LocalDownloadRetry, store: DemoStore) -> Bool {
        UIApplication.shared.isProtectedDataAvailable && foregroundInboxScope(store: store) == review.lease &&
            review.sourceStillMatches(in: store)
    }

    func retryDownload(_ review: LocalDownloadRetry, store: DemoStore, permitted: @escaping () -> Bool) async throws
        -> LocalDownloadRetryResult {
        func current() -> Bool { !Task.isCancelled && permitted() && permitsDownloadRetry(review, store: store) }
        guard current(), interactiveSendScope(store: store) == review.lease,
              localDownloadTasks(for: store).first(where: { $0.id == review.subject })?.phase.retryable == true
        else { throw NativeIssue.unavailable }
        if case .stickerPack(let pack) = review.subject {
            let (status, bundle) = await downloadStickerPack(pack)
            guard current() else { throw NativeIssue.unavailable }
            return .pack(status, bundle?.entries.count)
        }
        guard let row = review.message, let variant = review.subject.mcpVariant else { throw NativeIssue.unavailable }
        let key = row.key
        let isQuoted = review.subject.quoted
        let result: LocalDownloadRetryResult
        switch variant {
        case .file:
            guard let file = row.attachedFile else { throw NativeIssue.unavailable }
            let staging: AttachmentStaging
            if let ready = cachedFile(key) { staging = ready }
            else {
                staging = try AttachmentStaging(file: file)
                try await downloadFile(key, into: staging, permits: current)
            }
            result = .file(.init(staging: staging, url: staging.url, bytes: staging.expectedBytes))
        case .originalImage:
            let image: StagedOriginalPicture
            if !isQuoted, let ready = cachedOriginal(key) { image = ready }
            else {
                guard let offer = originalPictureOffer(key, quoted: isQuoted) else { throw NativeIssue.unavailable }
                image = try await downloadOriginalPicture(key, into: StagedOriginalPicture.prepare(offer),
                                                            quoted: isQuoted, permits: current)
            }
            result = .file(.init(staging: image.staging, url: image.url, bytes: image.byteCount))
        case .stickerThumbnail:
            result = .preview(try await previewStickerThumbnail(key, quoted: isQuoted, permits: current))
        case .standardImage, .thumbnail, .originalPreview:
            guard case .preview(let requested) = variant.cacheSlot else { throw NativeIssue.unavailable }
            result = .preview(try await previewPicture(key, using: requested, quoted: isQuoted, permits: current))
        case .standardVideo, .originalVideo:
            guard case .movie(let kind) = variant.cacheSlot,
                  let offer = row.attachedVideo?.copies.first(where: { $0.kind == kind }) else { throw NativeIssue.unavailable }
            let movie: StagedVideo
            if let ready = cachedVideo(key, kind: kind) { movie = ready }
            else {
                let staging = try offer.makeStaging(allowStandardRepresentation: true)
                let receipt = try await downloadVideo(key, copy: kind, into: staging, permits: current)
                movie = try StagedVideo(staging: staging, kind: kind, receipt: receipt)
            }
            result = .file(.init(staging: movie.staging, url: movie.url, bytes: movie.byteCount))
        case .voice, .voiceEncoded:
            let encoded = variant == .voiceEncoded
            let data = try await downloadVoice(key, encoded: encoded, permits: current)
            result = .file(try await .stage(data, name: encoded ? "语音.silk" : "语音.wav",
                                      maximum: encoded ? VoiceWave.maxEncodedBytes : VoiceWave.maxBytes))
        case .sticker:
            let data = try await downloadSticker(key, quoted: isQuoted, permits: current)
            let ext: String
            if data.starts(with: [0xff, 0xd8, 0xff]) { ext = "jpg" }
            else if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { ext = "png" }
            else if data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) { ext = "gif" }
            else if StickerFrames.isWebP(data) { ext = "webp" }
            else { throw NativeIssue.invalidReply }
            result = .file(try await .stage(data, name: "表情." + ext, maximum: StickerFrames.receiveLimit))
        case .channels:
            let clip = try await downloadChannels(key, permits: current)
            result = .file(.init(staging: clip.staging, url: clip.url, bytes: clip.byteCount))
        case .channelsCover: throw NativeIssue.unavailable // Not an admitted task subject.
        }
        guard current() else { throw NativeIssue.unavailable }
        return result
    }

    #endif

    func trimAutomaticMedia(_ inbox: DemoStore) {
        automaticMediaQueue.retain { item in
            stillOffers(item, inbox: inbox) && item.policy(inbox.mediaDownloadPolicy).admits(item.offer.bytes, for: item.slot.kind.downloadCategory) &&
                !hasInlineMedia(item, in: inbox)
        }
        var activity = automaticMediaActivity
        let sourceLost = activity.retain { stillOffers($0, inbox: inbox) }
        if sourceLost || activity.issues.count != automaticMediaActivity.issues.count {
            automaticMediaActivity = activity
        }
        if sourceLost {
            for task in automaticMediaTasks.values { task.cancel() }
        }
        var media = automaticMediaCache
        media.retain { stillOffers($0, inbox: inbox) }
        if media.entries.count != automaticMediaCache.entries.count { automaticMediaCache = media }
        automaticMediaWaiting = automaticMediaQueue.count
        automaticMediaCachedBytes = automaticMediaCache.bytes
    }

    /// The chat reports a visible row, not a URL or transport packet. Resolve
    /// it again in the active account before scheduling the existing driver.
    func prefetchVisibleHistoryMedia(_ key: MessageKey, reader: UUID, in store: DemoStore) {
        guard appInForeground, phase == .connected, inbox === store, !cleaningLocalStorage,
              store.mediaDownloadPolicy.visiblePreviewsEnabled, automaticMediaQueue.hasRoom(for: reader),
              let row = store.localReadMessage(key, thread: key.threadID),
              AutomaticMediaItem.supportsVisibleHistory(row) else { return }
        enqueueAutomaticMedia([row], inbox: store, visibleReader: reader)
        // The push-driven receiver can be asleep indefinitely on an idle chat.
        if automaticMediaWaiting > 0 {
            startAutomaticMediaIfAllowed()
            receptionWake?.signal()
        }
    }

    func prefetchGalleryAdjacent(_ entries: [ConversationMediaEntry], around index: Int, reader: UUID, in store: DemoStore) {
        guard appInForeground, phase == .connected, inbox === store, !entries.isEmpty else { return }
        for offset in [-1, 1] {
            let candidate = index + offset
            guard entries.indices.contains(candidate) else { continue }
            prefetchVisibleHistoryMedia(entries[candidate].key, reader: reader, in: store)
        }
    }

    /// A retry is an explicit new attempt at this preview only. It must not
    /// enable original-photo downloads or bypass the user's network policy.
    func retryPicturePreview(_ key: MessageKey, reader: UUID, in store: DemoStore) -> Bool {
        guard foregroundInboxScope(store: store) != nil, !cleaningLocalStorage, !mediaClearingPending,
              mediaQueueBlockedAccount != account, !pausesAutomaticMediaForCall,
              store.canViewLocalThread(key.threadID),
              let row = store.localReadMessage(key, thread: key.threadID), !store.isRecalled(row.serviceKey),
              row.attachedImage != nil else { return false }
        let policy = store.mediaDownloadPolicy.visiblePolicy
        guard store.mediaDownloadPolicy.visiblePreviewsEnabled,
              policy.allows(mediaNetwork, foreground: appInForeground),
              let plan = AutomaticMediaItem.plans(row, policy: policy, trigger: .visibleHistory,
                  originalBytes: { nil }, reservation: { kind, packet in
                      self.prefetchReservation(kind, key: key, packet: packet)
                  }).first, plan.slot.isPicturePreview, stillOffers(plan, inbox: store) else { return false }
        if hasInlineMedia(plan, in: store) {
            clearAutomaticIssue(key, kind: plan.slot.kind)
            return true
        }
        if activeAutomaticSlots.contains(plan.workSlot) { return true }
        guard automaticMediaQueue.hasRoom(for: reader), plan.minimumBytes <= mediaSessionBudget else { return false }
        automaticMediaQueue.requeue(plan, visibleReader: reader)
        automaticMediaWaiting = automaticMediaQueue.count
        startAutomaticMediaIfAllowed()
        receptionWake?.signal()
        return true
    }

    func withdrawVisibleHistoryMedia(reader: UUID, in store: DemoStore) {
        guard inbox === store else { return }
        automaticMediaQueue.removeVisible(reader: reader)
        if automaticMediaWaiting != automaticMediaQueue.count {
            automaticMediaWaiting = automaticMediaQueue.count
        }
    }

    func enqueueAutomaticMedia(_ rows: [ChatMessage], inbox: DemoStore, visibleReader: UUID? = nil) {
        let settings = inbox.mediaDownloadPolicy
        let trigger: AutomaticMediaItem.Trigger = visibleReader == nil ? .arrival : .visibleHistory
        let policy = trigger == .visibleHistory ? settings.visiblePolicy : settings
        guard appInForeground, policy.mode != .off else { return }
        for row in rows.reversed() {
            guard automaticMediaQueue.hasRoom(for: visibleReader) else { break }
            let candidates = AutomaticMediaItem.plans(row, policy: policy, trigger: trigger,
                previewsOnly: trigger == .visibleHistory, originalBytes: {
                originalPictureOffer(row.key)?.expectedBytes
            }, reservation: { kind, packet in
                prefetchReservation(kind, key: row.key, packet: packet,
                                    limit: ["sticker", "sticker_thumbnail"].contains(kind) ? policy.limit(for: .sticker) : nil)
            })
            for item in candidates where automaticMediaQueue.hasRoom(for: visibleReader) {
                guard !activeAutomaticSlots.contains(item.workSlot), stillOffers(item, inbox: inbox),
                      cachedMedia(item.key, kind: item.slot.kind) == nil, !hasInlineMedia(item, in: inbox) else { continue }
                automaticMediaQueue.enqueue(item, visibleReader: visibleReader)
            }
        }
        automaticMediaWaiting = automaticMediaQueue.count
    }

    private func hasInlineMedia(_ item: AutomaticMediaItem, in store: DemoStore) -> Bool {
        #if os(iOS)
        switch item.offer {
        case .preview(_, let variant, _): return hasCachedPictureVariant(item.key, variant: variant, in: store)
        case .moviePoster: return cachedVideoPoster(item.key, in: store) != nil
        default: break
        }
        #endif
        return false
    }

    private func prefetchReservation(_ kind: String, key: MessageKey, packet: Data, limit: UInt64? = nil) -> UInt64? {
        var lookup: [String: Any] = ["account": account, "kind": kind, "media": pictureLookup(key, packet: packet)]
        if let limit { lookup["limit"] = limit }
        guard let data = try? JSONSerialization.data(withJSONObject: lookup) else { return nil }
        let reserved = RustSession.mediaPrefetchReservation(data)
        return reserved > 0 ? reserved : nil
    }

    private func scheduleMediaResume(at atTime: ContinuousClock.Instant) {
        guard appInForeground, mediaResumeWake.map({ $0.at > atTime }) ?? true else { return }
        mediaResumeWake?.task.cancel()
        let token = automaticMediaToken
        mediaResumeWake = (atTime, Task { [weak self] in
            do { try await Task.sleep(until: atTime, clock: .continuous) } catch { return }
            guard let self, self.automaticMediaToken == token else { return }
            self.mediaResumeWake = nil
            self.startAutomaticMediaIfAllowed()
        })
    }

    private func pendingMediaVariants(_ arrival: SQLiteInbox.MediaArrival, row: ChatMessage?, in inbox: DemoStore)
        -> [AutomaticMediaItem] {
        guard let row, inbox.canViewLocalThread(row.threadID), !inbox.isRecalled(row.serviceKey),
              AutomaticMediaItem.supportsDurableArrival(row) else { return [] }
        let policy = inbox.mediaDownloadPolicy
        let candidates = AutomaticMediaItem.plans(row, policy: policy, originalBytes: {
            self.originalPictureOffer(row.key, packet: row.attachedImage?.protectedPacket)?.expectedBytes
        }, reservation: { kind, packet in
            self.prefetchReservation(kind, key: row.key, packet: packet,
                limit: ["sticker", "sticker_thumbnail"].contains(kind) ? policy.limit(for: .sticker) : nil)
        })
        // The page's throwing read already resolved the authoritative messages.
        // A secondary convenience lookup must not decide that a job is obsolete.
        return candidates.filter {
            (arrival.completed & $0.slot.kind.arrivalBit) == 0 &&
                cachedMedia($0.key, kind: $0.slot.kind) == nil && !hasInlineMedia($0, in: inbox)
        }
    }

    func downloadCenterPending(in store: DemoStore) async throws -> [LocalDownloadTask] {
        guard canManageLocalStorage(in: store), store.usesIndexedHistory, mediaPolicy.mode != .off else { return [] }
        let request = lease
        // Show the first batch without scanning the entire backlog. Opening
        // the center never downloads or acknowledges a job.
        let arrivals = try await store.mediaArrivals(after: nil, limit: 32)
        guard !arrivals.isEmpty else { return [] }
        let rows = try await store.mediaArrivalRows(Set(arrivals.map(\.key)))
        guard !Task.isCancelled, lease == request, canManageLocalStorage(in: store) else { return [] }
        return arrivals.flatMap { arrival in
            pendingMediaVariants(arrival, row: rows[arrival.key], in: store).map { item in
                LocalDownloadTask(id: .media(item.slot), phase: item.minimumBytes <= mediaSessionBudget ? .queued : .limited, date: nil)
            }
        }
    }

    private func nextDurableMedia(inbox: DemoStore, retryTurn: Bool, valid: @MainActor () -> Bool) async throws
        -> (item: AutomaticMediaItem, arrival: SQLiteInbox.MediaArrival)? {
        guard inbox.usesIndexedHistory, mediaPolicy.mode != .off else { return nil }
        // One turn per worker pool checks an indexed retry lane. This also
        // covers queues created by builds which gave every new row time zero.
        if retryTurn {
            let now = Date()
            let due = try await inbox.mediaArrivals(after: nil, retriesDueBy: now)
            guard valid() else { return nil }
            if !due.isEmpty {
                let rows = try await inbox.mediaArrivalRows(Set(due.map(\.key)))
                guard valid() else { return nil }
                for arrival in due where !activeAutomaticSlots.contains(where: { $0.key == arrival.key }) {
                    let variants = pendingMediaVariants(arrival, row: rows[arrival.key], in: inbox)
                    for retry in arrival.retries where retry.due <= now {
                        if let item = variants.first(where: {
                            $0.slot.kind.arrivalBit == retry.bit && $0.minimumBytes <= mediaSessionBudget &&
                            $0.policy(mediaPolicy).allows(mediaNetwork, foreground: appInForeground)
                        }) { return (item, arrival.pending(variants)) }
                    }
                }
            }
        }
        var after = mediaScanAfter
        mediaScanAfter = nil
        var sawPending = false
        var removedObsolete = false
        defer { if removedObsolete && valid() { downloadQueueRevision = UUID() } }
        // At most four indexed pages per turn. Resume after the last
        // inspected row, without dropping work over the current budget.
        for _ in 0..<4 {
            guard valid() else { return nil }
            let arrivals = try await inbox.mediaArrivals(after: after)
            guard valid() else { return nil }
            guard !arrivals.isEmpty else {
                automaticMediaWaiting = automaticMediaQueue.count + (sawPending ? 1 : 0)
                return nil
            }
            let rows = try await inbox.mediaArrivalRows(Set(arrivals.map(\.key)))
            guard valid() else { return nil }
            var best: (item: AutomaticMediaItem, arrival: SQLiteInbox.MediaArrival)?
            for arrival in arrivals {
                guard valid() else { return nil }
                let delay = arrival.readyAt.timeIntervalSinceNow
                if delay > 0 {
                    automaticMediaWaiting = automaticMediaQueue.count + 1
                    scheduleMediaResume(at: .now.advanced(by: .seconds(min(15, delay))))
                    return best
                }
                // All variants on a durable row share one receipt. Leave
                // in-flight rows alone and let other messages make progress.
                if activeAutomaticSlots.contains(where: { $0.key == arrival.key }) { continue }
                let missing = pendingMediaVariants(arrival, row: rows[arrival.key], in: inbox)
                if missing.isEmpty {
                    try await inbox.updateMediaArrival(arrival, bit: nil)
                    removedObsolete = true
                } else {
                    sawPending = true
                    let now = Date()
                    // A future retry must not delay a different quality, or
                    // be claimed early by the ordinary (non-retry) lane.
                    if let due = arrival.retries.first(where: { $0.due > now })?.due {
                        scheduleMediaResume(at: .now.advanced(by: .seconds(min(15, due.timeIntervalSince(now)))))
                    }
                    if let item = missing.filter({
                        arrival.canStart($0.slot.kind.arrivalBit, at: now) && $0.minimumBytes <= mediaSessionBudget &&
                            $0.policy(mediaPolicy).allows(mediaNetwork, foreground: appInForeground)
                    })
                        .min(by: { $0.offer.bytes < $1.offer.bytes }),
                       best.map({ item.offer.bytes < $0.item.offer.bytes }) ?? true {
                        best = (item, arrival.pending(missing))
                    }
                }
            }
            automaticMediaWaiting = automaticMediaQueue.count + (sawPending ? 1 : 0)
            if let best { return best }
            after = arrivals.last
        }
        if valid(), let after {
            mediaScanAfter = after
            scheduleMediaResume(at: .now.advanced(by: .milliseconds(250)))
        }
        return nil
    }

    func startAutomaticMediaIfAllowed() {
        guard phase == .connected, let inbox, !syncing, !updatingContactChanges, !pausesAutomaticMediaForCall,
              !hasBlockingScopedSend, automaticMediaTasks.count < Self.maxConcurrentAutomaticMedia,
              !mediaClearingPending, mediaQueueBlockedAccount != account,
              mediaPolicy.visiblePolicy.allows(mediaNetwork, foreground: appInForeground),
              !cleaningLocalStorage, inbox.usesIndexedHistory || automaticMediaQueue.count > 0 else { return }
        if let until = nextAutomaticMediaAfter, until > .now {
            scheduleMediaResume(at: until)
            return
        }
        trimAutomaticMedia(inbox)
        let token = automaticMediaToken, owner = lease
        while automaticMediaTasks.count < Self.maxConcurrentAutomaticMedia {
            let workerID = UUID()
            let task = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                var attempted = false
                var claimedSlot: AutomaticMediaItem.Slot?
                defer {
                    if let claimedSlot { self.activeAutomaticSlots.remove(claimedSlot) }
                    self.automaticMediaTasks.removeValue(forKey: workerID)
                    if self.automaticMediaToken == token, attempted, self.mediaQueueBlockedAccount != self.account {
                        self.scheduleMediaResume(at: .now.advanced(by: .milliseconds(100)))
                    }
                }
                @MainActor func inScope() -> Bool {
                    !Task.isCancelled && self.automaticMediaToken == token && self.lease == owner && self.inbox === inbox &&
                        self.phase == .connected && !self.cleaningLocalStorage && !self.mediaClearingPending &&
                        !self.pausesAutomaticMediaForCall && self.mediaQueueBlockedAccount != self.account &&
                        self.mediaPolicy.visiblePolicy.allows(self.mediaNetwork, foreground: self.appInForeground)
                }
                @MainActor func canStart() -> Bool {
                    inScope() && !self.syncing && !self.updatingContactChanges && !self.hasBlockingScopedSend
                }
                @MainActor func persist(_ arrival: SQLiteInbox.MediaArrival, bit: Int64, retry: Bool) async {
                    do {
                        try await inbox.updateMediaArrival(arrival, bit: bit, retry: retry)
                        if self.lease == owner, self.inbox === inbox { self.downloadQueueRevision = UUID() }
                    }
                    catch {
                        if self.lease == owner, self.inbox === inbox { self.pauseMediaQueueAfterStorageFailure() }
                    }
                }
                guard canStart() else { return }
                let item: AutomaticMediaItem
                var durable: SQLiteInbox.MediaArrival?
                self.mediaSelectionTurn = (self.mediaSelectionTurn + 1) % Self.maxConcurrentAutomaticMedia
                let retryTurn = self.mediaSelectionTurn == 0 && inbox.usesIndexedHistory && self.mediaPolicy.mode != .off
                if !retryTurn, let visible = self.automaticMediaQueue.takePreferred(visibleOnly: true, maximum: self.mediaSessionBudget,
                                                                         excluding: self.activeAutomaticSlots) {
                    item = visible
                } else {
                    do {
                        let selection = try await self.nextDurableMedia(inbox: inbox, retryTurn: retryTurn, valid: canStart)
                        guard canStart() else { return }
                        self.mediaQueueReadRetries = 0
                        if retryTurn, let selection,
                           selection.arrival.retry(for: selection.item.slot.kind.arrivalBit) != nil,
                           !self.activeAutomaticSlots.contains(where: { $0.key == selection.arrival.key }) {
                            item = selection.item
                            durable = selection.arrival
                        } else if let visible = self.automaticMediaQueue.takePreferred(visibleOnly: true, maximum: self.mediaSessionBudget,
                                                                                 excluding: self.activeAutomaticSlots) {
                            item = visible
                        } else if let selection,
                                  !self.activeAutomaticSlots.contains(where: { $0.key == selection.arrival.key }) {
                            item = selection.item
                            durable = selection.arrival
                        } else if let queued = self.automaticMediaQueue.takePreferred(maximum: self.mediaSessionBudget,
                                                                                       excluding: self.activeAutomaticSlots) {
                            item = queued
                        } else { return }
                    } catch {
                        guard inScope() else { return }
                        self.mediaQueueReadRetries += 1
                        switch self.mediaQueueReadRetries {
                        case 1: self.scheduleMediaResume(at: .now.advanced(by: .seconds(1)))
                        case 2: self.scheduleMediaResume(at: .now.advanced(by: .seconds(3)))
                        default: self.pauseMediaQueueAfterStorageFailure()
                        }
                        return
                    }
                }
                guard !self.activeAutomaticSlots.contains(item.workSlot) else { return }
                self.activeAutomaticSlots.insert(item.workSlot)
                claimedSlot = item.workSlot
                self.automaticMediaWaiting = max(self.automaticMediaWaiting, self.automaticMediaQueue.count)
                guard canStart(), item.policy(self.mediaPolicy).allows(self.mediaNetwork, foreground: self.appInForeground),
                      self.stillOffers(item, inbox: inbox) else {
                    if durable == nil {
                        self.automaticMediaQueue.releaseAttempt(item.workSlot)
                        if inScope(), self.stillOffers(item, inbox: inbox),
                           item.policy(self.mediaPolicy).allows(self.mediaNetwork, foreground: self.appInForeground) {
                            self.automaticMediaQueue.requeue(item)
                            self.automaticMediaWaiting = self.automaticMediaQueue.count
                            self.scheduleMediaResume(at: .now.advanced(by: .milliseconds(500)))
                        }
                    }
                    return
                }
                attempted = true
                if item.slot.isPicturePreview {
                    let outcome = await self.fetchAutomaticPicture(item, inbox: inbox, token: token,
                                                                   inScope: inScope, canStart: canStart)
                    if outcome == .interrupted && durable == nil {
                        self.automaticMediaQueue.releaseAttempt(item.workSlot)
                        if inScope(), self.stillOffers(item, inbox: inbox), !self.hasInlineMedia(item, in: inbox),
                           item.policy(self.mediaPolicy).allows(self.mediaNetwork, foreground: self.appInForeground) {
                            self.automaticMediaQueue.requeue(item)
                            self.automaticMediaWaiting = self.automaticMediaQueue.count
                            self.scheduleMediaResume(at: .now.advanced(by: .milliseconds(500)))
                        }
                    }
                    // One durable receipt for the plan, even when the thumbnail won.
                    if let durable, inScope(), outcome != .interrupted {
                        await persist(durable, bit: item.slot.kind.arrivalBit, retry: outcome == .retry)
                    }
                    return
                }
                guard let signal = try? FileTransferSignal() else {
                    if durable == nil { self.automaticMediaQueue.releaseAttempt(item.workSlot) }
                    return
                }
                self.automaticMediaActivity.begin(item)
                defer {
                    if self.lease == owner, self.inbox === inbox {
                        self.mediaSessionBudget -= min(self.mediaSessionBudget, signal.progress)
                    }
                    if self.automaticMediaToken == token { self.automaticMediaActivity.finish(item, failed: false) }
                }
                do {
                    let copy = try await AutomaticMediaDownlink.$signal.withValue(signal) {
                        try await self.prefetch(item, token: token)
                    }
                    guard inScope(), item.policy(self.mediaPolicy).allows(self.mediaNetwork, foreground: self.appInForeground),
                          self.stillOffers(item, inbox: inbox) else {
                        if durable == nil { self.automaticMediaQueue.releaseAttempt(item.workSlot) }
                        return
                    }
                    if self.cachedMedia(item.key, kind: item.slot.kind) == nil {
                        self.cacheAutomaticMedia(item, copy: copy)
                    }
                    self.automaticBusyRetries.removeValue(forKey: item.slot)
                    if let durable { await persist(durable, bit: item.slot.kind.arrivalBit, retry: false) }
                } catch {
                    guard inScope(), self.stillOffers(item, inbox: inbox) else {
                        if durable == nil { self.automaticMediaQueue.releaseAttempt(item.workSlot) }
                        return
                    }
                    if error is CancellationError {
                        if durable == nil { self.automaticMediaQueue.releaseAttempt(item.workSlot) }
                        return
                    }
                    let diagnostic = DownloadDiagnostic(.init(.media(item.slot)), error: error)
                    if diagnostic.failure.code == .busy {
                        if let durable {
                            let bit = item.slot.kind.arrivalBit
                            let count = (durable.retry(for: bit)?.attempts ?? 0) + 1
                            if count < SQLiteInbox.MediaArrival.maxAttempts {
                                await persist(durable, bit: bit, retry: true)
                                return
                            }
                        } else if self.automaticBusyRetries[item.slot, default: 0] < 3 {
                            self.automaticBusyRetries[item.slot, default: 0] += 1
                            self.automaticMediaQueue.requeue(item)
                            self.automaticMediaWaiting = self.automaticMediaQueue.count
                            self.scheduleMediaResume(at: .now.advanced(by: .milliseconds(500)))
                            return
                        }
                    }
                    self.automaticBusyRetries.removeValue(forKey: item.slot)
                    self.automaticMediaActivity.finish(item, failed: true, diagnostic: diagnostic)
                    if let durable {
                        let retry = [DownloadDiagnostic.Code.busy, .timeout, .transport].contains(diagnostic.failure.code)
                        await persist(durable, bit: item.slot.kind.arrivalBit, retry: retry)
                    }
                }
            }
            automaticMediaTasks[workerID] = task
            if automaticMediaQueue.count == 0 && !inbox.usesIndexedHistory { break }
        }
    }

    private enum PictureOutcome { case complete, retry, interrupted }

    /// Both qualities share a claim. Each actual transfer has its own reservation,
    /// progress counter and source checks. Never fall back to an original download.
    private func fetchAutomaticPicture(_ plan: AutomaticMediaItem, inbox: DemoStore, token: UUID,
                                       inScope: () -> Bool, canStart: () -> Bool) async -> PictureOutcome {
        var candidate = plan
        var delay = 500
        while inScope(), stillOffers(candidate, inbox: inbox),
              candidate.policy(mediaPolicy).allows(mediaNetwork, foreground: appInForeground) {
            if hasInlineMedia(candidate, in: inbox) {
                clearAutomaticIssue(plan.key, kind: plan.slot.kind)
                return .complete
            }
            guard canStart() else {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return .interrupted }
                continue
            }
            guard candidate.offer.bytes <= mediaSessionBudget else {
                if let fallback = candidate.thumbnailFallback { candidate = fallback; continue }
                automaticMediaActivity.skipForConnectionLimit(candidate)
                return .interrupted
            }
            let item = candidate
            guard let signal = try? FileTransferSignal() else { return .interrupted }
            automaticMediaActivity.begin(item)
            defer {
                if automaticMediaToken == token { automaticMediaActivity.finish(item, failed: false) }
            }
            do {
                defer {
                    if self.inbox === inbox && automaticMediaToken == token {
                        mediaSessionBudget -= min(mediaSessionBudget, signal.progress)
                    }
                }
                let copy = try await AutomaticMediaDownlink.$signal.withValue(signal) {
                    try await self.prefetch(item, token: token)
                }
                guard inScope(), stillOffers(item, inbox: inbox) else { return .interrupted }
                if cachedMedia(item.key, kind: item.slot.kind) == nil { cacheAutomaticMedia(item, copy: copy) }
                return .complete
            } catch {
                guard inScope(), stillOffers(item, inbox: inbox) else { return .interrupted }
                let diagnostic = DownloadDiagnostic(.init(.media(item.slot)), error: error)
                let cached = hasInlineMedia(item, in: inbox)
                // Local synchronization doesn't consume retries. Bound repeated
                // busy replies from the transport itself (0.5 / 1 / 2 seconds).
                let exhausted = diagnostic.failure.code == .busy && canStart() && delay > 2_000
                switch item.previewAction(for: exhausted ? .unavailable : diagnostic.failure.code, cached: cached) {
                case .stop:
                    if cached { clearAutomaticIssue(item.key, kind: item.slot.kind) }
                    return cached ? .complete : .interrupted
                case .wait:
                    // Contention is not a failed download. Keep this claim so another
                    // worker cannot start the same picture while the receiver is busy.
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return .interrupted }
                    if canStart() { delay = min(4_000, delay * 2) }
                case .fallback(let thumbnail):
                    candidate = thumbnail
                    delay = 500
                case .failed:
                    automaticMediaActivity.finish(item, failed: true, diagnostic: diagnostic)
                    return [.timeout, .transport].contains(diagnostic.failure.code) ? .retry : .complete
                }
            }
        }
        return .interrupted
    }

    private func cacheAutomaticMedia(_ item: AutomaticMediaItem, copy: AutomaticMediaCopy) {
        automaticMediaCache.insert(item, copy: copy)
        automaticMediaCachedBytes = automaticMediaCache.bytes
        if item.slot.isPicturePreview, automaticMediaCache.entry(for: item.slot)?.copy.ready == true {
            clearAutomaticIssue(item.key, kind: item.slot.kind)
        }
        if item.slot.kind == .sticker {
            verifiedStickerCacheRevision = UUID()
        }
    }

    private func observePrefetch<T>(_ item: AutomaticMediaItem, token: UUID, staging: AttachmentStaging,
                                     operation: () async throws -> T) async rethrows -> T {
        let observer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, self.automaticMediaToken == token,
                      let active = self.automaticMediaActivity.row(for: item.slot),
                      case .receiving(let previous, _) = active.phase else { return }
                let bytes = staging.currentBytes
                if bytes > previous { self.automaticMediaActivity.report(bytes, for: item) }
            }
        }
        defer { observer.cancel() }
        return try await operation()
    }

    private func prefetch(_ item: AutomaticMediaItem, token: UUID) async throws -> AutomaticMediaCopy {
        switch item.offer {
        case .file(let file):
            let target = try AttachmentStaging(file: file)
            return try await observePrefetch(item, token: token, staging: target) {
                try await downloadFile(item.key, into: target, automatic: true)
                return .file(target)
            }
        case .original(_, let bytes):
            let target = try StagedOriginalPicture.prepare(.known(bytes))
            return try await observePrefetch(item, token: token, staging: target) {
                .original(try await downloadOriginalPicture(item.key, into: target, automatic: true))
            }
        case .movie(let offer, let copy):
            if let inbox, let restored = await restoreCachedVideo(item.key, kind: copy.kind, in: inbox,
                                                                   permits: { self.stillOffers(item, inbox: inbox) }) {
                #if os(iOS)
                await publishCachedVideo(restored, key: item.key, kind: copy.kind) {
                    self.inbox === inbox && inbox.video(for: item.key) == offer
                }
                #endif
                return .movie(restored)
            }
            let target = try copy.makeStaging()
            return try await observePrefetch(item, token: token, staging: target) {
                let receipt = try await downloadVideo(item.key, copy: copy.kind, into: target, automatic: true)
                let movie = try StagedVideo(staging: target, kind: copy.kind, receipt: receipt)
                #if os(iOS)
                await publishCachedVideo(movie, key: item.key, kind: copy.kind) {
                    self.inbox?.video(for: item.key) == offer
                }
                #endif
                return .movie(movie)
            }
        case .moviePoster(let video, let budget):
            return .preview(try await previewVideoPoster(item.key, video: video, reservation: budget))
        case .preview(_, let variant, let budget):
            return .preview(try await previewPicture(item.key, using: variant, reservation: budget))
        case .voice(_, let budget):
            return .voice(try await downloadVoice(item.key, reservation: budget))
        case .sticker(_, let length, let reserved):
            return .sticker(try await downloadSticker(item.key, reservation: reserved ?? length))
        case .stickerThumbnail(_, let budget):
            return .preview(try await previewStickerThumbnail(item.key, reservation: budget))
        }
    }

    private func clearAutomaticIssue(_ key: MessageKey, kind: AutomaticMediaItem.Slot.Kind) {
        let slot = AutomaticMediaItem.Slot(key: key, kind: kind)
        if automaticMediaActivity.issues.contains(where: { $0.id.previewGroup == slot.previewGroup }) {
            automaticMediaActivity.clearIssue(slot)
        }
    }

    private func previewVideoPoster(_ key: MessageKey, video: AttachedVideo, reservation: UInt64) async throws -> PicturePresentation {
        guard !Task.isCancelled, phase == .connected, appInForeground, let inbox, let owner = link,
              !syncing, !hasBlockingScopedSend, inbox.video(for: key) == video, let packet = video.protectedPacket
        else { throw NativeIssue.unavailable }
        let cache = accountMediaSlot(key, "video-poster", packet)
        let digest = video.posterDigest ?? video.contentDigest
        let request = lease, cacheToken = automaticMediaToken
        func allowed() -> Bool {
            !Task.isCancelled && current(owner, request) && automaticMediaToken == cacheToken &&
                phase == .connected && appInForeground && self.inbox === inbox && inbox.video(for: key) == video
        }
        let payload: PicturePreviewPayload
        let presentation: PicturePresentation
        if let hit = SharedDecodedMediaCache.shared.poster(account: account, digest: digest) {
            guard allowed() else { throw NativeIssue.unavailable }
            presentation = .init(images: [hit], ends: [], cycles: nil, limited: false)
        } else if let existing = await cachedPresentation(cache, contentDigest: digest) {
            guard allowed() else { throw NativeIssue.unavailable }
            presentation = existing
        } else {
            guard allowed(), !syncing, !hasBlockingScopedSend else { throw NativeIssue.unavailable }
            activeScopedSends += 1
            activeAutomaticMediaFetches += 1
            defer {
                activeAutomaticMediaFetches -= 1
                activeScopedSends -= 1
            }
            let reply = try await owner.picturePreview([
                "media": pictureLookup(key, packet: packet), "variant": "video_poster", "reservation": reservation
            ])
            guard allowed(), acceptsRead(reply, owner: owner, request: request), reply.kind == "image",
                  let still = reply.imagePreview else { throw NativeIssue.unavailable }
            payload = .still(still, limited: false)
            presentation = try await payload.presentation()
            guard allowed() else { throw NativeIssue.unavailable }
            await storePresentation(payload, at: cache, contentDigest: digest)
        }
        guard allowed(), let frame = presentation.images.first else { throw NativeIssue.unavailable }
        SharedDecodedMediaCache.shared.storePoster(frame, account: account, digest: digest)
        #if os(iOS)
        rememberMediaStill(frame, key: key, packet: packet)
        #endif
        return presentation
    }

    private func picturePreviewSlotVariant(_ variant: PictureVariant) -> String {
        switch variant {
        case .standard: "picture-preview-standard-v2"
        case .thumbnail, .original: "picture-preview-" + variant.rawValue
        }
    }

    private func accountMediaSlot(_ key: MessageKey, _ variant: String, _ packet: Data,
                                  quoted: Bool = false) -> AccountMediaCache.Slot {
        .init(account: account, key: key, variant: quoted ? "quote-" + variant : variant, packet: packet)
    }

    private func cachedPresentation(_ slot: AccountMediaCache.Slot, contentDigest: String? = nil) async -> PicturePresentation? {
        let data: Data?
        if let contentDigest {
            data = await AccountMediaCache.shared.loadByContent(digest: contentDigest, intoSlot: slot, format: "preview", maximum: 2 * 1024 * 1024)
        } else {
            data = await AccountMediaCache.shared.load(slot, format: "preview", maximum: 2 * 1024 * 1024)
        }
        guard let data, let payload = try? PropertyListDecoder().decode(PicturePreviewPayload.self, from: data) else { return nil }
        return try? await payload.presentation()
    }

    private func storePresentation(_ payload: PicturePreviewPayload, at slot: AccountMediaCache.Slot, contentDigest: String? = nil) async {
        if let data = try? PropertyListEncoder().encode(payload) {
            await AccountMediaCache.shared.save(slot, data: data, format: "preview", contentDigest: contentDigest)
        }
    }

    #if os(iOS)
    enum RetainedRecallCache {
        case picture(PicturePresentation), sticker(StickerFrames), voice(Data), video(StagedVideo), file(AttachmentStaging)
    }

    /// Read only cache entries verified before recall. No method in this
    /// path may fetch from a CDN or reopen a revoked download offer.
    func retainedRecallCache(_ key: MessageKey, in store: DemoStore, previewOnly: Bool) async -> RetainedRecallCache? {
        guard appInForeground, messageInboxForDisplay === store,
              let row = store.retainedRecalledMessage(key) else { return nil }
        let owner = lease, cacheEpoch = automaticMediaToken
        func allowed() -> Bool {
            !Task.isCancelled && appInForeground && lease == owner && automaticMediaToken == cacheEpoch &&
                messageInboxForDisplay === store && store.isRecalled(row.serviceKey)
        }
        if let picture = row.attachedImage, let packet = picture.protectedPacket {
            let variants = ["picture-preview-standard-v2", "picture-preview-standard", "picture-preview-thumbnail", "picture-original-still"]
            for variant in variants {
                guard allowed() else { return nil }
                if let preview = await cachedPresentation(accountMediaSlot(key, variant, packet)), allowed() {
                    return .picture(preview)
                }
            }
        } else if let sticker = row.attachedSticker {
            if let packet = sticker.protectedPacket, let digest = sticker.digest,
               let length = prefetchReservation("sticker_length", key: key, packet: packet),
               let cache = try? VerifiedStickerCache.appCache(account: account) {
                let worker = Task.detached(priority: .utility) {
                    guard let data = cache.load(key, digest: digest, length: length), !Task.isCancelled else { return nil as StickerFrames? }
                    return try? StickerFrames.decode(data, onlyGIF: false)
                }
                let frames = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if let frames, allowed() { return .sticker(frames) }
            }
            if allowed(), let packet = sticker.thumbnailPacket,
               let still = await cachedPresentation(accountMediaSlot(key, "sticker-thumbnail", packet)), allowed() {
                return .picture(still)
            }
        } else if let video = row.attachedVideo, let packet = video.protectedPacket {
            if previewOnly {
                if let poster = await cachedPresentation(accountMediaSlot(key, "video-poster", packet)), allowed() {
                    return .picture(poster)
                }
            } else {
                for copy in video.copies where allowed() {
                    guard let stage = try? copy.makeStaging(),
                          let result = await AccountMediaCache.shared.restore(accountMediaSlot(key, "video-" + copy.kind.rawValue, packet),
                              to: stage, formats: ["mp4", "mov"]), allowed(),
                          let format = VideoFileReceipt.Format(rawValue: result.format),
                          let movie = try? StagedVideo(staging: stage, kind: copy.kind, receipt: .init(
                              file: .init(byteCount: result.bytes, sha256: result.sha256), format: format)) else { continue }
                    return .video(movie)
                }
            }
        } else if !previewOnly, let voice = row.attachedVoice, let packet = voice.protectedPacket,
                  let bytes = await AccountMediaCache.shared.load(accountMediaSlot(key, "voice-wave", packet),
                      format: "voice", maximum: VoiceWave.maxBytes), allowed(), VoiceWave.accepts(bytes) {
            return .voice(bytes)
        } else if !previewOnly, let file = row.attachedFile, let packet = file.protectedPacket,
                  let stage = try? AttachmentStaging(file: file),
                  await AccountMediaCache.shared.restore(accountMediaSlot(key, "file", packet),
                      to: stage, formats: ["file"]) != nil, allowed() {
            return .file(stage)
        }
        return nil
    }
    #endif

    /// Cache hits are local and do not require enabling automatic network downloads.
    func restoreVisibleCachedMedia(_ key: MessageKey, in store: DemoStore) async {
        guard phase == .connected, appInForeground, inbox === store,
              let row = store.localReadMessage(key, thread: key.threadID) else { return }
        let owner = lease, generation = automaticMediaToken
        var candidates: [(AutomaticMediaItem, String, Data, String?, PictureVariant?)] = []
        if let picture = row.attachedImage, let packet = picture.protectedPacket {
            for variant: PictureVariant in [.standard, .thumbnail] where picture.variants.contains(variant) {
                candidates.append((.init(key: key, offer: .preview(picture, variant, bytes: 1)),
                                   picturePreviewSlotVariant(variant), packet, picture.contentDigest, variant))
            }
        }
        if let sticker = row.attachedSticker, let packet = sticker.thumbnailPacket {
            candidates.append((.init(key: key, offer: .stickerThumbnail(sticker, bytes: 1)),
                               "sticker-thumbnail", packet, nil, nil))
        }
        var restoredStandard = false
        for (item, variant, packet, contentDigest, pictureVariant) in candidates {
            if pictureVariant == .thumbnail && restoredStandard { continue }
            guard !Task.isCancelled, lease == owner, automaticMediaToken == generation,
                  phase == .connected, appInForeground, inbox === store, stillOffers(item, inbox: store) else { return }
            if cachedMedia(key, kind: item.slot.kind) != nil {
                if pictureVariant == .standard { restoredStandard = true }
                continue
            }
            if let pictureVariant,
               let shared = SharedDecodedMediaCache.shared.picture(account: account, variant: pictureVariant.rawValue, digest: contentDigest) {
                cacheAutomaticMedia(item, copy: .preview(shared))
                if pictureVariant == .standard { restoredStandard = true }
                continue
            }
            guard let image = await cachedPresentation(accountMediaSlot(key, variant, packet), contentDigest: contentDigest) else { continue }
            guard !Task.isCancelled, lease == owner, automaticMediaToken == generation,
                  phase == .connected, appInForeground, inbox === store, stillOffers(item, inbox: store) else { return }
            if let pictureVariant {
                SharedDecodedMediaCache.shared.storePicture(image, account: account, variant: pictureVariant.rawValue, digest: contentDigest)
                if pictureVariant == .standard { restoredStandard = true }
            }
            cacheAutomaticMedia(item, copy: .preview(image))
        }
        #if os(iOS)
        if let picture = row.attachedImage, let packet = picture.protectedPacket,
           cachedConversationPicture(key, in: store) == nil,
           let image = await cachedPresentation(accountMediaSlot(key, "picture-original-still", packet), contentDigest: picture.contentDigest)?.images.first,
           !Task.isCancelled, lease == owner, automaticMediaToken == generation, appInForeground,
           phase == .connected, inbox === store, store.picture(for: key) == picture {
            rememberMediaStill(image, key: key, packet: packet)
        }
        if let video = row.attachedVideo, let packet = video.protectedPacket,
           cachedVideoPoster(key, in: store) == nil {
            let posterDigest = video.posterDigest ?? video.contentDigest
            if let hit = SharedDecodedMediaCache.shared.poster(account: account, digest: posterDigest) {
                rememberMediaStill(hit, key: key, packet: packet)
            } else if let image = await cachedPresentation(accountMediaSlot(key, "video-poster", packet), contentDigest: posterDigest)?.images.first,
                      !Task.isCancelled, lease == owner, automaticMediaToken == generation, appInForeground,
                      phase == .connected, inbox === store, store.video(for: key) == video {
                SharedDecodedMediaCache.shared.storePoster(image, account: account, digest: posterDigest)
                rememberMediaStill(image, key: key, packet: packet)
            }
        }
        #endif
        if let voice = row.attachedVoice, let packet = voice.protectedPacket, !hasCachedVoice(key),
           let wave = await AccountMediaCache.shared.load(accountMediaSlot(key, "voice-wave", packet),
                                                         format: "voice", maximum: 16 * 1024 * 1024),
           VoiceWave.accepts(wave), !Task.isCancelled, lease == owner, automaticMediaToken == generation,
           appInForeground, phase == .connected, inbox === store, store.voice(for: key) == voice {
            cacheAutomaticMedia(.init(key: key, offer: .voice(voice, bytes: 1)), copy: .voice(wave))
        }
    }

    func hasCachedVoice(_ key: MessageKey, cachedOnly: Bool = false) -> Bool { cachedMedia(key, kind: .voice, cachedOnly: cachedOnly) != nil }

    #if os(iOS)
    func cachedVideoPoster(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> CGImage? {
        guard inbox === store, phase == .connected, canAccessPairingData,
              let video = store.video(for: key, cachedOnly: cachedOnly),
              let packet = video.protectedPacket
        else { return nil }
        if let hit = mediaStills.image(for: key, packet: packet) { return hit }
        return SharedDecodedMediaCache.shared.poster(account: account, digest: video.posterDigest ?? video.contentDigest)
    }

    private func rememberMediaStill(_ image: CGImage, key: MessageKey, packet: Data) {
        mediaStills.set(image, for: key, packet: packet)
        if inbox?.picture(for: key)?.protectedPacket == packet {
            clearAutomaticIssue(key, kind: .preview(.standard))
        }
    }

    func publishCachedVideo(_ movie: StagedVideo, key: MessageKey, kind: VideoKind, permits: () -> Bool = { true }) async {
        guard permits(), !Task.isCancelled, phase == .connected, appInForeground, movie.ready, let inbox,
              let video = inbox.video(for: key), let packet = video.protectedPacket,
              let offered = video.copies.first(where: { $0.kind == kind }) else { return }
        let owner = lease, generation = automaticMediaToken
        cacheAutomaticMedia(.init(key: key, offer: .movie(video, offered)), copy: .movie(movie))
        if cachedVideoPoster(key, in: inbox) != nil { return }
        let generator = AVAssetImageGenerator(asset: movie.asset)
        generator.maximumSize = CGSize(width: 320, height: 320)
        generator.appliesPreferredTrackTransform = true
        guard let frame = try? await generator.image(at: .zero).image, permits(), !Task.isCancelled,
              lease == owner, automaticMediaToken == generation, phase == .connected, appInForeground,
              self.inbox === inbox, inbox.video(for: key) == video else { return }
        rememberMediaStill(frame, key: key, packet: packet)
        let bytes = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(output, frame, nil)
        guard CGImageDestinationFinalize(output) else { return }
        await storePresentation(.still(bytes as Data, limited: false),
                                at: accountMediaSlot(key, "video-poster", packet))
    }
    #endif

    func restoreCachedVideo(_ key: MessageKey, kind: VideoKind, in store: DemoStore,
                            permits: () -> Bool) async -> StagedVideo? {
        guard permits(), !Task.isCancelled, appInForeground, phase == .connected, inbox === store else { return nil }
        if let ready = cachedVideo(key, kind: kind) { return ready }
        guard let video = store.video(for: key), let packet = video.protectedPacket,
              let offered = video.copies.first(where: { $0.kind == kind }),
              let staging = try? offered.makeStaging(allowStandardRepresentation: true) else { return nil }
        let owner = lease, generation = automaticMediaToken
        guard let hit = await AccountMediaCache.shared.restore(accountMediaSlot(key, "video-" + kind.rawValue, packet),
                  to: staging, formats: ["mp4", "mov"]),
              let format = VideoFileReceipt.Format(rawValue: hit.format),
              permits(), !Task.isCancelled, lease == owner, automaticMediaToken == generation, appInForeground,
              phase == .connected, inbox === store, store.video(for: key) == video else { return nil }
        return try? StagedVideo(staging: staging, kind: kind, receipt: .init(
            file: .init(byteCount: hit.bytes, sha256: hit.sha256), format: format))
    }

    func restoreCachedFile(_ key: MessageKey, in store: DemoStore, permits: () -> Bool) async -> AttachmentStaging? {
        guard permits(), !Task.isCancelled, appInForeground, phase == .connected, inbox === store else { return nil }
        if let ready = cachedFile(key) { return ready }
        guard let file = store.file(for: key), let packet = file.protectedPacket,
              let stage = try? AttachmentStaging(file: file) else { return nil }
        let owner = lease, generation = automaticMediaToken
        guard await AccountMediaCache.shared.restore(accountMediaSlot(key, "file", packet),
                  to: stage, formats: ["file"]) != nil,
              permits(), !Task.isCancelled, lease == owner, automaticMediaToken == generation, appInForeground,
              phase == .connected, inbox === store, store.file(for: key) == file else { return nil }
        cacheAutomaticMedia(.init(key: key, offer: .file(file)), copy: .file(stage))
        return stage
    }

    func cachedFile(_ key: MessageKey, cachedOnly: Bool = false) -> AttachmentStaging? {
        guard let entry = cachedMedia(key, kind: .file, cachedOnly: cachedOnly), case .file(let copy) = entry.copy else { return nil }
        return copy
    }

    func cachedOriginal(_ key: MessageKey) -> StagedOriginalPicture? {
        guard let entry = cachedMedia(key, kind: .original), case .original(let copy) = entry.copy else { return nil }
        return copy
    }

    func cachedVideo(_ key: MessageKey, kind: VideoKind) -> StagedVideo? {
        guard let entry = cachedMedia(key, kind: .movie(kind)),
              case .movie(let copy) = entry.copy else { return nil }
        return copy
    }

    #if os(iOS)
    func cachedConversationMediaImage(_ key: MessageKey, in store: DemoStore) -> CGImage? {
        cachedConversationPicture(key, in: store)?.images.first
    }

    func hasCachedPictureVariant(_ key: MessageKey, variant: PictureVariant, in store: DemoStore, cachedOnly: Bool = false) -> Bool {
        guard inbox === store, store.canViewLocalThread(key.threadID) else { return false }
        let accepted: [PictureVariant]
        switch variant {
        case .standard: accepted = [.standard, .original]
        case .original: accepted = [.original]
        case .thumbnail: accepted = [.standard, .original, .thumbnail]
        }
        for item in accepted {
            if cachedMedia(key, kind: .preview(item), cachedOnly: cachedOnly) != nil {
                return true
            }
        }
        if variant == .original && cachedMedia(key, kind: .original, cachedOnly: cachedOnly) != nil {
            return true
        }
        guard phase == .connected, canAccessPairingData,
              let attached = store.picture(for: key, cachedOnly: cachedOnly),
              let packet = attached.protectedPacket else { return false }
        if variant != .original && mediaStills.image(for: key, packet: packet) != nil {
            return true
        }
        if let digest = attached.contentDigest {
            for item in accepted {
                if SharedDecodedMediaCache.shared.picture(account: account, variant: item.rawValue, digest: digest) != nil {
                    return true
                }
            }
        }
        return false
    }

    func hasPreferredConversationPicture(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> Bool {
        if store.picture(for: key, cachedOnly: cachedOnly)?.variants.contains(.standard) == true {
            return hasCachedPictureVariant(key, variant: .standard, in: store, cachedOnly: cachedOnly)
        }
        return cachedConversationPicture(key, in: store, cachedOnly: cachedOnly) != nil
    }

    func cachedConversationPicture(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> PicturePresentation? {
        guard inbox === store, store.canViewLocalThread(key.threadID) else { return nil }
        for variant: PictureVariant in [.standard, .original, .thumbnail] {
            if let entry = cachedMedia(key, kind: .preview(variant), cachedOnly: cachedOnly),
               case .preview(let presentation) = entry.copy {
                return presentation
            }
        }
        guard phase == .connected, canAccessPairingData,
              let attached = store.picture(for: key, cachedOnly: cachedOnly),
              let packet = attached.protectedPacket else { return nil }
        if let still = mediaStills.image(for: key, packet: packet) {
            return .init(images: [still], ends: [], cycles: nil, limited: false)
        }
        if let digest = attached.contentDigest {
            for variant: PictureVariant in [.standard, .original, .thumbnail] {
                if let shared = SharedDecodedMediaCache.shared.picture(account: account, variant: variant.rawValue, digest: digest) {
                    return shared
                }
            }
        }
        return nil
    }

    func extractMediaGroups(for messages: [ChatMessage]) async -> [MessageKey: (id: String, count: Int?)] {
        guard phase == .connected, let owner = link else { return [:] }
        var candidates: [(key: MessageKey, packet: String)] = []
        for message in messages where message.imageGroupID == nil {
            guard let packet = message.attachedImage?.protectedPacket ?? message.attachedVideo?.protectedPacket,
                  !packet.isEmpty else { continue }
            candidates.append((key: message.key, packet: packet.base64EncodedString()))
        }
        guard !candidates.isEmpty else { return [:] }
        var discovered: [MessageKey: (id: String, count: Int?)] = [:]
        let batchSize = 128
        var offset = 0
        while offset < candidates.count {
            if Task.isCancelled { break }
            let end = min(offset + batchSize, candidates.count)
            let batch = Array(candidates[offset..<end])
            offset = end
            guard let reply = try? await owner.call([
                "action": "media_group_info",
                "packets": batch.map(\.packet)
            ]),
            reply.kind == "media_group_info",
            let groups = reply.mediaGroups,
            groups.count == batch.count else { continue }
            for (item, info) in zip(batch, groups) {
                guard let info, !info.id.isEmpty else { continue }
                discovered[item.key] = (id: info.id, count: info.count)
            }
        }
        return discovered
    }
    #endif

    func cachedStickerAnimation(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> Data? {
        guard inbox === store, store.canViewLocalThread(key.threadID),
              let entry = cachedMedia(key, kind: .sticker, cachedOnly: cachedOnly), case .sticker(let bytes) = entry.copy else { return nil }
        return bytes
    }

    func restoreVerifiedStickerAnimation(_ key: MessageKey, in store: DemoStore) async -> Data? {
        guard phase == .connected, appInForeground, inbox === store,
              store.canViewLocalThread(key.threadID), let sticker = store.sticker(for: key),
              let packet = sticker.protectedPacket, let digest = sticker.digest,
              let length = prefetchReservation("sticker_length", key: key, packet: packet),
              let cache = try? VerifiedStickerCache.appCache(account: account) else { return nil }
        let owner = lease
        let generation = automaticMediaToken
        let task = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return nil as Data? }
            return cache.load(key, digest: digest, length: length)
        }
        let data = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, phase == .connected, appInForeground, lease == owner, inbox === store,
              automaticMediaToken == generation, store.sticker(for: key) == sticker else { return nil }
        return data
    }

    func cachedStickerThumbnail(_ key: MessageKey, in store: DemoStore, cachedOnly: Bool = false) -> CGImage? {
        guard inbox === store, store.canViewLocalThread(key.threadID),
              let entry = cachedMedia(key, kind: .stickerThumbnail, cachedOnly: cachedOnly),
              case .preview(let still) = entry.copy else { return nil }
        return still.images.first
    }

    private func cachedMedia(_ key: MessageKey, kind: AutomaticMediaItem.Slot.Kind, cachedOnly: Bool = false) -> AutomaticMediaCache.Entry? {
        guard phase == .connected, canAccessPairingData, let inbox else { return nil }
        let slot = AutomaticMediaItem.Slot(key: key, kind: kind)
        guard let entry = automaticMediaCache.entry(for: slot),
              stillOffers(entry.item, inbox: inbox, cachedOnly: cachedOnly),
              entry.copy.ready else { return nil }
        return entry
    }
    func previewPicture(_ key: MessageKey, using variant: PictureVariant, reservation: UInt64? = nil,
                        quoted: Bool = false, permits: () -> Bool = { true }) async throws -> PicturePresentation {
        guard permits() else { throw NativeIssue.unavailable }
        let slot: AutomaticMediaItem.Slot.Kind = .preview(variant)
        func source(_ store: DemoStore) -> AttachedPicture? {
            return quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
        }
        if reservation == nil {
            if !quoted, let cached = cachedMedia(key, kind: slot), case .preview(let image) = cached.copy {
                clearAutomaticIssue(key, kind: slot)
                return image
            }
            let ownerLease = lease, sourceInbox = inbox
            await yieldAutomaticMedia(prefer: quoted ? nil : .init(key: key, kind: slot))
            guard permits(), !Task.isCancelled, lease == ownerLease, inbox === sourceInbox else {
                throw NativeIssue.unavailable
            }
            if !quoted, let cached = cachedMedia(key, kind: slot), case .preview(let image) = cached.copy {
                clearAutomaticIssue(key, kind: slot)
                return image
            }
        }
        func checkAvailability() throws {
            if reservation != nil && (syncing || updatingContactChanges || hasBlockingScopedSend) {
                throw DownloadDiagnostic.Failure(stage: .prepare, code: .busy)
            }
        }
        try checkAvailability()
        guard permits(), !Task.isCancelled, phase == .connected,
              let owner = link, let inbox,
              let image = source(inbox), image.variants.contains(variant),
              let packet = image.protectedPacket else { throw NativeIssue.unavailable }
        let cache = accountMediaSlot(key, picturePreviewSlotVariant(variant), packet, quoted: quoted)
        let digest = image.contentDigest
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox &&
                phase == .connected && automaticMediaToken == generation && source(inbox) == image
        }
        if !quoted, let shared = SharedDecodedMediaCache.shared.picture(account: account, variant: variant.rawValue, digest: digest) {
            guard valid() else { throw NativeIssue.unavailable }
            cacheAutomaticMedia(.init(key: key, offer: .preview(image, variant, bytes: reservation ?? 1)), copy: .preview(shared))
            return shared
        }
        if let restored = await cachedPresentation(cache, contentDigest: digest) {
            guard valid() else { throw NativeIssue.unavailable }
            SharedDecodedMediaCache.shared.storePicture(restored, account: account, variant: variant.rawValue, digest: digest)
            if !quoted {
                cacheAutomaticMedia(.init(key: key, offer: .preview(image, variant, bytes: reservation ?? 1)), copy: .preview(restored))
            }
            return restored
        }
        guard valid() else { throw NativeIssue.unavailable }
        try checkAvailability()
        let flightKey = !quoted ? digest.map { "\(account)|\(variant.rawValue)|\($0)" } : nil
        if let flightKey, let existing = inFlightPreviews[flightKey] {
            let shared = try await existing.value
            guard valid() else { throw NativeIssue.unavailable }
            cacheAutomaticMedia(.init(key: key, offer: .preview(image, variant, bytes: reservation ?? 1)), copy: .preview(shared))
            return shared
        }
        let tracked = reservation == nil ? trackDownload(.attachment(key, kind: slot, quoted: quoted)) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        if reservation != nil { activeAutomaticMediaFetches += 1 }
        defer {
            if reservation != nil { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        let fetchTask = Task<PicturePresentation, Error> {
            var control: [String: Any] = ["media": pictureLookup(key, packet: packet), "variant": variant.rawValue]
            if let reservation { control["reservation"] = reservation }
            let reply = try await owner.picturePreview(control)
            guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
            guard reply.kind == "image" else { throw mediaRejection(reply, work: tracked) }
            let payload: PicturePreviewPayload
            switch (reply.imagePreview, reply.pictureMotion) {
            case (let still?, nil): payload = .still(still, limited: reply.previewLimited == true)
            case (nil, let motion?) where reply.previewLimited != true: payload = .motion(motion)
            default: throw NativeIssue.invalidReply
            }
            let rendered = try await observeDownloadFailure(tracked) {
                do { return try await payload.presentation() }
                catch {
                    if Task.isCancelled { throw CancellationError() }
                    throw DownloadDiagnostic.Failure(stage: .decode, code: .unsupported)
                }
            }
            SharedDecodedMediaCache.shared.storePicture(rendered, account: account, variant: variant.rawValue, digest: digest)
            await storePresentation(payload, at: cache, contentDigest: digest)
            return rendered
        }
        if let flightKey { inFlightPreviews[flightKey] = fetchTask }
        defer { if let flightKey { inFlightPreviews.removeValue(forKey: flightKey) } }
        let rendered = try await fetchTask.value
        guard permits(), !Task.isCancelled, valid() else { throw NativeIssue.unavailable }
        if !quoted {
            cacheAutomaticMedia(.init(key: key, offer: .preview(image, variant, bytes: reservation ?? 1)), copy: .preview(rendered))
        }
        verifiedForTasks = true
        return rendered
    }

    func pictureLookup(_ key: MessageKey, packet: Data) -> [String: String] {
        ["thread": key.threadID, "server_id": key.serverOrLocalID, "packet": packet.base64EncodedString()]
    }

    /// Derive availability and the optional length from the bound packet,
    /// including older inboxes that projected only compressed copies.
    func originalPictureOffer(_ key: MessageKey, quoted: Bool = false) -> OriginalPictureOffer? {
        guard phase == .connected, let inbox else { return nil }
        return originalPictureOffer(key, packet: (quoted ? inbox.quotedMedia(for: key)?.image : inbox.picture(for: key))?.protectedPacket)
    }

    private func originalPictureOffer(_ key: MessageKey, packet: Data?) -> OriginalPictureOffer? {
        guard let packet, let data = try? JSONSerialization.data(withJSONObject: [
                "account": account, "image": pictureLookup(key, packet: packet)
              ]) else { return nil }
        let info = RustSession.originalPictureOffer(data)
        return OriginalPictureOffer(bridgeCode: info)
    }

    func downloadOriginalPicture(_ key: MessageKey, into staging: AttachmentStaging, automatic: Bool = false,
                                 quoted: Bool = false, permits: () -> Bool = { true }) async throws
        -> StagedOriginalPicture {
        func source(_ store: DemoStore) -> AttachedPicture? {
            quoted ? store.quotedMedia(for: key)?.image : store.picture(for: key)
        }
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia(prefer: quoted ? nil : .init(key: key, kind: .original)) }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0,
              staging.name == StagedOriginalPicture.stagingName,
              let offer = source(inbox), let packet = offer.protectedPacket,
              originalPictureOffer(key, quoted: quoted)?.boundary == staging.boundary else { throw NativeIssue.unavailable }
        let disk = accountMediaSlot(key, "picture-source-original", packet, quoted: quoted)
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox &&
                phase == .connected && automaticMediaToken == generation && source(inbox) == offer
        }
        let originalFormats: Set<String> = ["jpg", "png", "gif", "webp", "wxgf"]
        let cachedOriginal = if let digest = offer.contentDigest {
            await AccountMediaCache.shared.restoreByContent(digest: digest, intoSlot: disk, to: staging, formats: originalFormats)
        } else {
            await AccountMediaCache.shared.restore(disk, to: staging, formats: originalFormats)
        }
        if let cached = cachedOriginal,
           let format = OriginalPictureReceipt.Format(rawValue: cached.format) {
            guard valid() else { throw NativeIssue.unavailable }
            let copy = try StagedOriginalPicture(staging: staging, receipt: .init(
                file: .init(byteCount: cached.bytes, sha256: cached.sha256), format: format))
            staging.keepableOriginal = .init(slot: disk, receipt: .init(byteCount: cached.bytes, sha256: cached.sha256), format: cached.format)
            if !quoted { cacheAutomaticMedia(.init(key: key, offer: .original(offer, bytes: copy.byteCount)), copy: .original(copy)) }
            return copy
        }
        guard valid(), !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0 else { throw NativeIssue.unavailable }
        let tracked = !automatic ? trackDownload(.attachment(key, kind: .original, quoted: quoted), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        if automatic { activeAutomaticMediaFetches += 1 }
        defer {
            if automatic { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        let reply = try await owner.streamFile(pictureLookup(key, packet: packet), into: staging, kind: .originalPicture)
        guard permits(), !Task.isCancelled, acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              source(inbox) == offer else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedPicture", let receipt = reply.verifiedPicture
        else { throw mediaRejection(reply, work: tracked) }
        let copy = try StagedOriginalPicture(staging: staging, receipt: receipt)
        guard valid() else { throw NativeIssue.unavailable }
        if !quoted {
            clearAutomaticIssue(key, kind: .original)
            cacheAutomaticMedia(.init(key: key, offer: .original(offer, bytes: copy.byteCount)), copy: .original(copy))
        }
        staging.keepableOriginal = .init(slot: disk, receipt: receipt.file, format: receipt.format.rawValue)
        await AccountMediaCache.shared.save(disk, staging: staging, url: copy.url, receipt: receipt.file, format: receipt.format.rawValue, contentDigest: offer.contentDigest)
        guard valid() else { throw NativeIssue.unavailable }
        #if os(iOS)
        if !quoted, cachedConversationPicture(key, in: inbox) == nil, let still = await copy.displayStill(), valid(),
           let frame = (try? await PicturePreviewPayload.still(still, limited: false).presentation())?.images.first, valid() {
            rememberMediaStill(frame, key: key, packet: packet)
            await storePresentation(.still(still, limited: false), at: accountMediaSlot(key, "picture-original-still", packet))
        }
        #endif
        guard valid() else { throw NativeIssue.unavailable }
        verifiedForTasks = true
        return copy
    }

    /// A JPEG from the server's independently verified derivative route is
    /// never restored through, or published to, the original picture slot.
    func transcodedPicture(_ key: MessageKey, into staging: AttachmentStaging, quoted: Bool,
                           cachedOnly: Bool, permits: () -> Bool) async throws -> StagedOriginalPicture? {
        guard permits(), !Task.isCancelled, appInForeground, phase == .connected, let owner = link,
              let inbox, staging.name == StagedOriginalPicture.stagingName,
              staging.boundary == .atMost(StagedOriginalPicture.maxBytes) else { throw NativeIssue.unavailable }
        func source() -> AttachedPicture? {
            quoted ? inbox.quotedMedia(for: key)?.image : inbox.picture(for: key)
        }
        guard let offer = source(), let packet = offer.protectedPacket,
              originalPictureOffer(key, quoted: quoted) != nil else { throw NativeIssue.unavailable }
        let request = lease, generation = receptionGeneration, cacheGeneration = automaticMediaToken
        func valid() -> Bool {
            permits() && receiving(owner, request, generation) && self.inbox === inbox &&
                automaticMediaToken == cacheGeneration && source() == offer
        }
        let slot = accountMediaSlot(key, "picture-source-transcoded-jpeg", packet, quoted: quoted)
        if let hit = await AccountMediaCache.shared.restore(slot, to: staging, formats: ["jpg"]) {
            guard valid() else { throw NativeIssue.unavailable }
            return try StagedOriginalPicture(staging: staging, receipt: .init(
                file: .init(byteCount: hit.bytes, sha256: hit.sha256), format: .jpg), transcoded: true)
        }
        if cachedOnly { return nil }
        guard valid(), !syncing, activeScopedSends == 0 else { throw NativeIssue.unavailable }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        var input: [String: Any] = pictureLookup(key, packet: packet)
        input["transcoded"] = true
        let reply = try await owner.streamFile(input, into: staging, kind: .originalPicture)
        guard valid(), acceptsRead(reply, owner: owner, request: request) else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedTranscodedPicture", let receipt = reply.verifiedTranscodedPicture,
              receipt.format == .jpg else { throw mediaRejection(reply, work: nil) }
        let copy = try StagedOriginalPicture(staging: staging, receipt: receipt, transcoded: true)
        await AccountMediaCache.shared.save(slot, staging: staging, url: copy.url, receipt: receipt.file, format: "jpg")
        guard valid() else { throw NativeIssue.unavailable }
        return copy
    }

    func expandCard(_ original: ChatMessage, owner: NativeLink, inbox: DemoStore,
                            request: UUID, generation: UInt64) async -> Bool {
        guard receiving(owner, request, generation), let packet = original.pendingCardPacket,
              inbox.snapshot.messages.contains(original), !readingForward else { return false }
        readingForward = true
        defer { if current(owner, request) { readingForward = false } }
        let reply = try? await owner.call([
            "action":"expand_card", "generation":generation, "thread":original.threadID,
            "server_id":original.id, "packet":packet.base64EncodedString(),
        ])
        guard let reply, receiving(owner, request, generation), self.inbox === inbox,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "expanded", let card = reply.expanded else { return false }
        return inbox.retainExpandedCard(card, replacing: original)
    }

    func loadForwarded(_ key: MessageKey) async throws -> ForwardedText {
        guard !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, !readingForward, let stub = inbox.forwarded(for: key),
              let packet = stub.protectedPacket, stub.isValid else { throw NativeIssue.unavailable }
        let request = lease
        readingForward = true
        activeScopedSends += 1
        defer {
            readingForward = false
            activeScopedSends -= 1
        }
        let reply = try await owner.call([
            "action": "forwarded", "thread": key.threadID, "server_id": key.serverOrLocalID,
            "packet": packet.base64EncodedString()
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled,
              self.inbox === inbox, inbox.forwarded(for: key) == stub,
              reply.kind == "forwarded", let text = reply.forwarded, text.isValid else { throw NativeIssue.unavailable }
        _ = inbox.retainForwarded(text, for: key, expected: stub)
        return text
    }

    func recall(_ target: RecallTarget, confirmedThread: String) async -> RecallOutcome {
        await recall(target, confirmedThread: confirmedThread, permitted: { true })
    }

    #if os(iOS)
    #endif

    func recall(_ target: RecallTarget, confirmedThread: String, permitted: () -> Bool) async -> RecallOutcome {
        guard phase == .connected, let owner = link, !syncing, !Task.isCancelled,
              target.source.account == account, target.key.threadID == confirmedThread,
              inbox?.ownsPendingRecall(target) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(["action": "recall", "intent": [
                "account": account, "recipient": target.key.threadID,
                "confirmed_recipient": confirmedThread, "server_id": target.key.serverOrLocalID,
                "source_operation": target.source.operation, "local_id": target.source.clientID,
                "created_at": target.source.createdAt, "isFile": target.isFile
            ]])
            // The frozen store retains the result for this exact request,
            // even if the UI disconnected while the service was replying.
            switch reply.kind {
            case "recall_accepted": return .accepted
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func permitsOrdinaryMessage(to peer: String) -> Bool {
        !PrivateThread(account: account, peer: peer).enabled
    }

    func submit(_ intent: TextSubmission) async -> TextSubmissionOutcome {
        guard intent.delivery.keywordTestRevision == nil else { return .notSubmitted }
        return await submitText(intent, authorized: { true })
    }

    func submitText(_ intent: TextSubmission, authorized: () -> Bool) async -> TextSubmissionOutcome {
        guard intent.matchesRequest else { return .notSubmitted }
        await yieldAutomaticMedia()
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), authorized(), !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.account == account, inbox?.canMessageIdentity(intent.confirmedRecipient) == true,
              intent.delivery.recipient == intent.confirmedRecipient else { return .notSubmitted }
        let isScoped = intent.quote != nil || !intent.mentions.isEmpty || intent.mentionEveryone || intent.delivery.keywordTestRevision != nil
        if isScoped {
            guard !syncing, inbox?.permitsMentions(intent.mentions, in: intent.confirmedRecipient,
                                                  everyone: intent.mentionEveryone) == true,
                  !intent.mentionEveryone || inbox?.ownsPendingMentionEveryone(intent) == true else {
                return .notSubmitted
            }
        }
        var command: [String: Any] = [
                "action": "send_text",
                "operation": intent.delivery.operation,
                "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt,
                "account": account,
                "recipient": intent.delivery.recipient,
                "confirmed_recipient": intent.confirmedRecipient,
                "body": intent.body,
                "mentions": intent.mentions,
                "mention_everyone": intent.mentionEveryone,
        ]
        if let original = intent.quote {
            guard !syncing, original.key.threadID == intent.confirmedRecipient,
                  var expected = inbox?.quoteOriginal(original.key) else { return .notSubmitted }
            if let partial = original.partialText, !partial.isEmpty {
                guard expected.body.contains(partial), partial != expected.body else { return .notSubmitted }
                expected.partialText = partial
            }
            guard expected == original else { return .notSubmitted }
            var quote: [String: Any] = [
                "thread": original.key.threadID, "server_id": original.key.serverOrLocalID,
                "body": original.body, "sent_at": original.sentAt, "outgoing": original.outgoing,
                "message_type": original.messageType,
            ]
            if let sender = original.groupSenderID { quote["group_sender"] = sender }
            if let partial = original.partialText, !partial.isEmpty { quote["partial_text"] = partial }
            command["quote"] = quote
        }
        if isScoped { activeScopedSends += 1 }
        defer { if isScoped { activeScopedSends -= 1 } }
        do {
            let reply = try await owner.call(command)
            // Even if the user disconnected, retain a correlated receipt in
            // the old account's outbox. It cannot update another account.
            switch reply.kind {
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func attachmentStagingScope(in store: DemoStore, recipient: String) -> UUID? {
        guard phase == .connected, inbox === store, link != nil,
              store.canMessageIdentity(recipient) else { return nil }
        return lease
    }

    func attachmentBatchScope(in store: DemoStore, recipient: String) -> UUID? {
        guard appInForeground else { return nil }
        return attachmentStagingScope(in: store, recipient: recipient)
    }

    func submitPicture(_ intent: PictureSubmission) async -> TextSubmissionOutcome {
        await submitPicture(intent, permitted: { intent.delivery.forwardBatch == nil && intent.delivery.mcpPictureFingerprint == nil })
    }

    private func submitPicture(_ intent: PictureSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingPicture(intent) == true, permitted() else { return .notSubmitted }
        var control: [String: Any] = [
            "operation": intent.delivery.operation,
            "client_id": intent.delivery.clientID,
            "created_at": intent.delivery.createdAt,
            "account": account,
            "recipient": intent.delivery.recipient,
            "confirmed_recipient": intent.confirmedRecipient
        ]
        if let gid = intent.imageGroupID, !gid.isEmpty, let count = intent.imageGroupCount, count >= 2 {
            control["image_group_id"] = gid
            control["image_group_count"] = count
        }
        if let qid = intent.quoteServerID, !qid.isEmpty, let qts = intent.quoteCreatedAt, qts > 0 {
            control["quote_server_id"] = qid
            control["quote_created_at"] = qts
            if let qbody = intent.quoteBody, !qbody.isEmpty,
               let qpartial = intent.quotePartialText, !qpartial.isEmpty {
                control["quote_body"] = qbody
                control["quote_partial_text"] = qpartial
            }
        }
        if let original = intent.picture.original {
            guard !syncing, activeScopedSends == 0, diskFileSignal == nil,
                  original.staging.ready, let signal = try? FileTransferSignal() else { return .notSubmitted }
            let size = original.staging.expectedBytes
            return await runDiskTransfer(owner: owner, signal: signal, operation: intent.delivery.operation,
                                         recipient: intent.confirmedRecipient, size: size) {
                try await owner.sendDiskFile([
                    "picture": control, "byte_count": size, "sha256": original.sha256
                ], staging: original.staging, signal: signal, picture: intent.picture)
            }
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call(control, binary: .picture(intent.picture))
            // A receipt belongs to this old account's row even if it arrived
            // just after disconnect. Do not replay an ambiguous handoff.
            switch reply.kind {
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func destroyPrivateConversation(_ thread: PrivateThread, store: DemoStore,
                                    cutoff: TimeInterval) async throws {
        guard account == thread.account, store.snapshot.account == account, foregroundInboxScope(store: store) != nil,
              thread.destroyCutoff == cutoff, !syncing, !cleaningLocalStorage else { throw PrivateThread.Issue.unavailable }
        let scope = lease
        cleaningLocalStorage = true
        defer { cleaningLocalStorage = false; receptionWake?.signal() }
        await yieldAutomaticMedia()
        guard foregroundInboxScope(store: store) == scope, !syncing, activeScopedSends == 0,
              thread.destroyCutoff == cutoff else { throw PrivateThread.Issue.unavailable }
        let selected = try store.selectPrivateDestruction(thread: thread.peer)
        let ids = try Set(thread.records().map(\.id))
        let keys = selected.keys.union(selected.serviceKeys)
        try Task.checkCancellation()
        try store.commitPrivateDestruction(selected, thread: thread.peer, through: cutoff, archivedIDs: ids)
        automaticMediaQueue.retain { !keys.contains($0.key) }
        _ = automaticMediaActivity.retain { !keys.contains($0.key) }
        automaticMediaCache.retain { !keys.contains($0.key) }
        automaticMediaCachedBytes = automaticMediaCache.bytes
        manualDownloadJournal.removeMessages(keys)
        downloadQueueRevision = UUID()
        // Also drain a prior committed attempt with no remaining message rows.
        // Keep the vault locked until the authenticated caller can finish.
        do { try await store.drainMediaCleanup(thread: thread.peer) }
        catch { store.resumeMediaCleanup(); throw error }
        guard !Task.isCancelled, foregroundInboxScope(store: store) == scope, !syncing,
              thread.destroyCutoff == cutoff else { throw PrivateThread.Issue.unavailable }
        try thread.finishDestruction()
    }

    enum ConversationDeletionResult { case deleted, cacheCleanupIncomplete }

    func deleteConversation(_ thread: String, store: DemoStore) async throws -> ConversationDeletionResult {
        guard let scope = foregroundInboxScope(store: store), account == store.snapshot.account,
              !syncing, !cleaningLocalStorage, activeScopedSends == 0 else {
            throw InboxError.conflictingReplay
        }
        let owner = account
        cleaningLocalStorage = true
        defer { cleaningLocalStorage = false; receptionWake?.signal() }
        await yieldAutomaticMedia()
        guard foregroundInboxScope(store: store) == scope, account == owner, store.snapshot.account == owner,
              !syncing, activeScopedSends == 0 else {
            throw InboxError.conflictingReplay
        }
        // No queue, journal or file changes on validation failure or SQLite rollback.
        let keys = try store.commitConversationDeletion(thread: thread)
        automaticMediaQueue.retain { $0.key.threadID != thread }
        _ = automaticMediaActivity.retain { $0.key.threadID != thread }
        automaticMediaCache.retain { $0.key.threadID != thread }
        automaticMediaCachedBytes = automaticMediaCache.bytes
        mediaStills.removeAll(threadID: thread)
        ForwardedMediaCache.shared.clear(account: owner, thread: thread)
        manualDownloadJournal.removeMessages(keys)
        downloadQueueRevision = UUID()
        do {
            try await store.drainMediaCleanup(thread: thread)
            return .deleted
        } catch {
            store.resumeMediaCleanup()
            return .cacheCleanupIncomplete
        }
    }

    func downloadFile(_ key: MessageKey, into staging: AttachmentStaging, automatic: Bool = false, permits: () -> Bool = { true }) async throws {
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia(prefer: .init(key: key, kind: .file)) }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0,
              let file = inbox.file(for: key), let packet = file.protectedPacket,
              file.byteCount == staging.expectedBytes, file.name == staging.name, file.isValid else {
            throw NativeIssue.unavailable
        }
        let privateThread = PrivateMessageCodec.id(for: file.name).map { _ in PrivateThread(account: account, peer: key.threadID) }
        guard privateThread?.destroyCutoff == nil else { throw NativeIssue.unavailable }
        let disk = accountMediaSlot(key, "file", packet)
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            privateThread?.destroyCutoff == nil && permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox &&
                phase == .connected && automaticMediaToken == generation && inbox.file(for: key) == file
        }
        let cachedFile = if let digest = file.contentDigest {
            await AccountMediaCache.shared.restoreByContent(digest: digest, intoSlot: disk, to: staging, formats: ["file"])
        } else {
            await AccountMediaCache.shared.restore(disk, to: staging, formats: ["file"])
        }
        if let cached = cachedFile {
            guard valid() else { throw NativeIssue.unavailable }
            staging.keepableOriginal = .init(slot: disk, receipt: .init(byteCount: cached.bytes, sha256: cached.sha256), format: cached.format)
            cacheAutomaticMedia(.init(key: key, offer: .file(file)), copy: .file(staging))
            retainPrivateAttachment(file, staging: staging, key: key, in: inbox)
            return
        }
        guard valid(), !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0 else { throw NativeIssue.unavailable }
        let tracked = !automatic ? trackDownload(.media(.init(key: key, kind: .file)), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        if automatic { activeAutomaticMediaFetches += 1 }
        defer {
            if automatic { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        let reply = try await owner.streamFile([
            "thread":key.threadID, "server_id":key.serverOrLocalID, "packet":packet.base64EncodedString()
        ], into: staging)
        guard permits(), acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              inbox.file(for: key) == file, !Task.isCancelled else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedFile", let verified = reply.verifiedFile, staging.matches(verified)
        else { throw mediaRejection(reply, work: tracked) }
        guard valid() else { throw NativeIssue.unavailable }
        clearAutomaticIssue(key, kind: .file)
        cacheAutomaticMedia(.init(key: key, offer: .file(file)), copy: .file(staging))
        staging.keepableOriginal = .init(slot: disk, receipt: verified, format: "file")
        await AccountMediaCache.shared.save(disk, staging: staging, url: staging.url, receipt: verified, format: "file", contentDigest: file.contentDigest)
        guard valid() else { throw NativeIssue.unavailable }
        retainPrivateAttachment(file, staging: staging, key: key, in: inbox)
        verifiedForTasks = true
    }

    private func retainPrivateAttachment(_ file: AttachedFile, staging: AttachmentStaging, key: MessageKey, in store: DemoStore) {
        guard let id = PrivateMessageCodec.id(for: file.name),
              let bytes = file.byteCount, (1...UInt64(PrivateMessageCodec.maxEnvelope)).contains(bytes),
              store.isCachedOrdinaryContact(key.threadID),
              let row = store.localReadMessage(key, thread: key.threadID), row.attachedFile == file else { return }
        let thread = PrivateThread(account: account, peer: key.threadID)
        guard !thread.deleted(id), (try? thread.load()?.pair) != nil else { return }
        let outgoing = row.outgoing, date = Date(timeIntervalSince1970: row.timestamp)
        Task.detached(priority: .utility) {
            if let data = try? staging.readBoundedCopy(at: staging.url, confirmedBytes: bytes, maximum: PrivateMessageCodec.maxEnvelope) {
                _ = try? thread.retain(data, id: id, outgoing: outgoing, date: date)
            }
        }
    }

    func submitPrivateFile(_ intent: FileSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        await submitFile(intent, permitted: {
            permitted() && PrivateThread(account: self.account, peer: intent.confirmedRecipient).destroyCutoff == nil &&
                !self.permitsOrdinaryMessage(to: intent.confirmedRecipient) &&
                self.inbox?.isCachedOrdinaryContact(intent.confirmedRecipient) == true &&
                PrivateMessageCodec.id(for: intent.file.name) != nil && intent.delivery.mcpFileFingerprint == nil
        })
    }

    func submitFile(_ intent: FileSubmission) async -> TextSubmissionOutcome {
        await submitFile(intent, permitted: {
            self.permitsOrdinaryMessage(to: intent.confirmedRecipient) && intent.delivery.forwardBatch == nil && intent.delivery.mcpFileFingerprint == nil
        })
    }

    private func submitFile(_ intent: FileSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.phase == .submitting, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call([
                "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                "created_at": intent.delivery.createdAt, "account": account,
                "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient,
                "name": intent.file.name
            ], binary: .file(intent.file))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func restoreCachedChannels(_ source: ChannelsVideoSource, permits: () -> Bool) async -> StagedChannelsVideo? {
        guard let owner = link, let inbox else { return nil }
        let request = lease, generation = receptionGeneration, cache = automaticMediaToken
        func valid() -> Bool {
            permits() && receiving(owner, request, generation) && self.inbox === inbox &&
                automaticMediaToken == cache &&
                source.matches(account: account, key: source.key, card: inbox.channelsCard(for: source.key))
        }
        guard valid(), let stage = try? StagedChannelsVideo.makeStaging() else { return nil }
        let slot = accountMediaSlot(source.key, "channels-video", source.packet)
        guard let hit = await AccountMediaCache.shared.restore(slot, to: stage, formats: ["mp4"]), valid() else { return nil }
        let receipt = AttachmentReceipt(byteCount: hit.bytes, sha256: hit.sha256)
        guard let copy = try? await StagedChannelsVideo.validate(stage, receipt: receipt, source: source), valid() else { return nil }
        return copy
    }

    func downloadChannels(_ key: MessageKey, onBytes: ((UInt64) -> Void)? = nil,
                          permits: @escaping () -> Bool = { true }) async throws -> StagedChannelsVideo {
        guard permits(), !Task.isCancelled, appInForeground, phase == .connected, let owner = link, let inbox,
              !syncing, activeScopedSends == 0, let card = inbox.channelsCard(for: key),
              let source = ChannelsVideoSource(account: account, key: key, card: card)
        else { throw NativeIssue.unavailable }
        let request = lease, generation = receptionGeneration, cacheGeneration = automaticMediaToken
        func ownsCopy() -> Bool {
            permits() && receiving(owner, request, generation) && self.inbox === inbox &&
                automaticMediaToken == cacheGeneration &&
                source.matches(account: account, key: key, card: inbox.channelsCard(for: key))
        }
        let disk = accountMediaSlot(key, "channels-video", source.packet)
        if let copy = await restoreCachedChannels(source, permits: ownsCopy) { return copy }
        guard ownsCopy(), !Task.isCancelled, !syncing, activeScopedSends == 0 else { throw NativeIssue.unavailable }
        let stage = try StagedChannelsVideo.makeStaging()
        let tracked = trackDownload(.channels(key), staging: stage)
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        let signal = try FileTransferSignal()
        let monitor = Task {
            var last: UInt64 = 0
            while !Task.isCancelled {
                guard ownsCopy() else { signal.cancel(); return }
                let received = signal.progress
                if received > last && received <= UInt64(PrivateClip.channelsMaxBytes) {
                    onBytes?(received)
                    last = received
                }
                do { try await Task.sleep(for: .milliseconds(175)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        let reply = try await observeDownloadFailure(tracked) {
            try await owner.streamFile([
                "thread": key.threadID, "server_id": key.serverOrLocalID, "packet": source.packet.base64EncodedString()
            ], into: stage, kind: .channels, signal: signal)
        }
        guard ownsCopy() else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedFile", let receipt = reply.verifiedFile else {
            throw mediaRejection(reply, work: tracked)
        }
        let copy = try await observeDownloadFailure(tracked) {
            try await StagedChannelsVideo.validate(stage, receipt: receipt, source: source)
        }
        guard ownsCopy(), copy.ready else { throw NativeIssue.unavailable }
        await AccountMediaCache.shared.save(disk, staging: stage, url: copy.url, receipt: receipt, format: "mp4")
        guard ownsCopy(), !Task.isCancelled else { throw NativeIssue.unavailable }
        verifiedForTasks = true
        return copy
    }

    func downloadVideo(_ key: MessageKey, copy: VideoKind, into staging: AttachmentStaging, automatic: Bool = false, permits: () -> Bool = { true }) async throws
        -> VideoFileReceipt {
        guard permits() else { throw NativeIssue.unavailable }
        if !automatic { await yieldAutomaticMedia(prefer: .init(key: key, kind: .movie(copy))) }
        guard permits(), !Task.isCancelled, phase == .connected, let owner = link, let inbox,
              !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0,
              let video = inbox.video(for: key), let packet = video.protectedPacket,
              let offered = video.copies.first(where: { $0.kind == copy }),
              staging.name == "movie.part" else { throw NativeIssue.unavailable }
        let standardCap: UInt64?
        switch staging.boundary {
        case .exact(let length) where length == offered.byteCount: standardCap = nil
        case .atMost(let cap) where !automatic && copy == .standard &&
                cap >= offered.byteCount && cap <= AttachedVideo.maxReceiveBytes: standardCap = cap
        default: throw NativeIssue.unavailable
        }
        let disk = accountMediaSlot(key, "video-" + copy.rawValue, packet)
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox &&
                phase == .connected && automaticMediaToken == generation && inbox.video(for: key) == video
        }
        let cachedVideo = if copy == .original, let digest = video.contentDigest {
            await AccountMediaCache.shared.restoreByContent(digest: digest, intoSlot: disk, to: staging, formats: ["mp4", "mov"])
        } else {
            await AccountMediaCache.shared.restore(disk, to: staging, formats: ["mp4", "mov"])
        }
        if let cached = cachedVideo,
           let format = VideoFileReceipt.Format(rawValue: cached.format) {
            guard valid() else { throw NativeIssue.unavailable }
            let receipt = AttachmentReceipt(byteCount: cached.bytes, sha256: cached.sha256)
            if copy == .original { staging.keepableOriginal = .init(slot: disk, receipt: receipt, format: cached.format) }
            return .init(file: receipt, format: format)
        }
        guard valid(), !syncing, automatic ? !hasBlockingScopedSend : activeScopedSends == 0 else { throw NativeIssue.unavailable }
        let tracked = !automatic ? trackDownload(.media(.init(key: key, kind: .movie(copy))), staging: staging) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        if automatic { activeAutomaticMediaFetches += 1 }
        defer {
            if automatic { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        var control: [String: Any] = [
            "thread": key.threadID, "server_id": key.serverOrLocalID, "packet": packet.base64EncodedString(),
            "copy": copy.rawValue
        ]
        if let standardCap { control["standard_cap"] = standardCap }
        let reply = try await owner.streamFile(control, into: staging, kind: .video)
        guard permits(), acceptsRead(reply, owner: owner, request: request), self.inbox === inbox,
              inbox.video(for: key) == video, !Task.isCancelled else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedVideo", let verified = reply.verifiedVideo,
              verified.file.isValid, staging.ready(at: staging.url, confirmedBytes: verified.file.byteCount)
        else { throw mediaRejection(reply, work: tracked) }
        guard valid() else { throw NativeIssue.unavailable }
        if copy == .original {
            staging.keepableOriginal = .init(slot: disk, receipt: verified.file, format: verified.format.rawValue)
        }
        await AccountMediaCache.shared.save(disk, staging: staging, url: staging.url, receipt: verified.file, format: verified.format.rawValue, contentDigest: copy == .original ? video.contentDigest : nil)
        guard valid() else { throw NativeIssue.unavailable }
        if !automatic { clearAutomaticIssue(key, kind: .movie(copy)) }
        verifiedForTasks = true
        return verified
    }

    func cancelDiskFileSend(in thread: String) {
        guard let progress = diskFileProgress, progress.recipient == thread, progress.stage < 5 else { return }
        diskFileSignal?.cancel()
    }

    func submitDiskFile(_ intent: DiskFileSubmission) async -> TextSubmissionOutcome {
        await submitDiskFile(intent, permitted: { intent.delivery.forwardBatch == nil })
    }

    private func submitDiskFile(_ intent: DiskFileSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link,
              !syncing, activeScopedSends == 0, diskFileSignal == nil,
              inbox?.ownsPendingDiskFile(intent) == true, permitted(),
              let signal = try? FileTransferSignal() else { return .notSubmitted }
        let operation = intent.delivery.operation
        let id = intent.confirmedRecipient
        let size = intent.file.staging.expectedBytes
        return await runDiskTransfer(owner: owner, signal: signal, operation: operation, recipient: id, size: size) {
            try await owner.sendDiskFile([
                "operation":operation,"client_id":intent.delivery.clientID,"created_at":intent.delivery.createdAt,
                "account":account,"recipient":intent.delivery.recipient,"confirmed_recipient":id,
                "name":intent.file.staging.name,"byte_count":size,"sha256":intent.file.sha256
            ], staging: intent.file.staging, signal: signal)
        }
    }

    func hasCompletedUpload(_ review: FailedFileRetry, in store: DemoStore) -> Bool {
        foregroundInboxScope(store: store) != nil && review.original.completedUploadPending == true &&
            completedUploadOffers.contains { $0.operation == review.original.operation && $0.deadline > .now }
    }

    private func rememberCompletedUpload(_ operation: String, deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(300))) {
        completedUploadOffers.removeAll { $0.operation == operation || $0.deadline <= .now }
        guard deadline > .now else { return }
        completedUploadOffers.append((operation, deadline))
        if completedUploadOffers.count > 8 { completedUploadOffers.removeFirst() }
    }

    func submitCompletedUpload(_ intent: TextDelivery, review: FailedFileRetry, scope: UUID, store: DemoStore,
                               permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: review.key.threadID), !Task.isCancelled, permitted(), foregroundInboxScope(store: store) == scope,
              !syncing, activeScopedSends == 0, let owner = link,
              store.ownsCompletedUploadSubmission(intent, reviewed: review), let size = review.file.byteCount,
              let offer = completedUploadOffers.first(where: { $0.operation == intent.operation && $0.deadline > .now })
        else { return .notSubmitted }
        completedUploadOffers.removeAll { $0.operation == intent.operation }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let reply = try await owner.call([
                "action": "resume_completed_file", "intent": [
                    "operation": intent.operation, "client_id": intent.clientID, "created_at": intent.createdAt,
                    "account": account, "recipient": intent.recipient, "confirmed_recipient": review.key.threadID,
                    "name": review.file.name, "byte_count": size, "sha256": review.sha256
                ]
            ])
            switch reply.kind {
            case "file_upload_ready":
                if current(owner, scope), appInForeground { rememberCompletedUpload(intent.operation, deadline: offer.deadline) }
                return .completedFileUpload
            case "accepted": return reply.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    private func runDiskTransfer(owner: NativeLink, signal: FileTransferSignal, operation: String,
                                 recipient id: String, size: UInt64,
                                 submit: () async throws -> NativeReply) async -> TextSubmissionOutcome {
        let request = lease
        diskFileSignal = signal
        diskFileProgress = .init(recipient: id, operation: operation, total: size, bytes: 0, stage: 1)
        activeScopedSends += 1
        let observer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, self.current(owner, request), self.diskFileProgress?.operation == operation else { return }
                let packed = signal.progress
                let stage = UInt8(packed >> 56)
                if stage > 0 {
                    self.diskFileProgress = .init(recipient: id, operation: operation, total: size,
                                                  bytes: min(size, packed & 0x00ff_ffff_ffff_ffff), stage: stage)
                }
            }
        }
        defer {
            observer.cancel()
            activeScopedSends -= 1
            if diskFileSignal === signal { diskFileSignal = nil; diskFileProgress = nil }
        }
        do {
            let receipt = try await submit()
            switch receipt.kind {
            case "file_upload_ready":
                if current(owner, request), appInForeground { rememberCompletedUpload(operation) }
                return .completedFileUpload
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch NativeIssue.sourceCannotOpen {
            return .notSubmitted
        } catch {
            return .needsReview
        }
    }

    func submitVideo(_ intent: VideoSubmission) async -> TextSubmissionOutcome {
        await submitVideo(intent, permitted: { intent.delivery.forwardBatch == nil && intent.delivery.mcpVideoFingerprint == nil })
    }

    private func submitVideo(_ intent: VideoSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingVideo(intent) == true, permitted() else { return .notSubmitted }
        var control: [String: Any] = [
            "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
            "created_at": intent.delivery.createdAt, "account": account,
            "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient,
            "seconds": intent.video.seconds
        ]
        if let gid = intent.imageGroupID, !gid.isEmpty, let count = intent.imageGroupCount, count >= 2 {
            control["image_group_id"] = gid
            control["image_group_count"] = count
        }
        if let qid = intent.quoteServerID, !qid.isEmpty, let qts = intent.quoteCreatedAt, qts > 0 {
            control["quote_server_id"] = qid
            control["quote_created_at"] = qts
            if let qbody = intent.quoteBody, !qbody.isEmpty,
               let qpartial = intent.quotePartialText, !qpartial.isEmpty {
                control["quote_body"] = qbody
                control["quote_partial_text"] = qpartial
            }
        }
        if let original = intent.video.original {
            guard !syncing, activeScopedSends == 0, diskFileSignal == nil,
                  original.staging.ready, let signal = try? FileTransferSignal() else { return .notSubmitted }
            let size = original.staging.expectedBytes
            return await runDiskTransfer(owner: owner, signal: signal, operation: intent.delivery.operation,
                                         recipient: intent.confirmedRecipient, size: size) {
                try await owner.sendDiskFile([
                    "video": control, "name": original.staging.name, "byte_count": size, "sha256": original.sha256
                ], staging: original.staging, signal: signal, video: intent.video)
            }
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call(control, binary: .video(intent.video))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func downloadVoice(_ key: MessageKey, reservation: UInt64? = nil, encoded: Bool = false,
                       permits: () -> Bool = { true }) async throws -> Data {
        guard permits() else { throw NativeIssue.unavailable }
        if reservation == nil {
            if !encoded, let cached = cachedMedia(key, kind: .voice), case .voice(let wave) = cached.copy { return wave }
            await yieldAutomaticMedia(prefer: encoded ? nil : .init(key: key, kind: .voice))
        }
        guard permits(), !Task.isCancelled, phase == .connected, reservation == nil || (!syncing && !hasBlockingScopedSend),
              let owner = link, let inbox,
              let voice = inbox.voice(for: key), let packet = voice.protectedPacket else {
            throw NativeIssue.unavailable
        }
        let disk = accountMediaSlot(key, encoded ? "voice-silk" : "voice-wave", packet)
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox &&
                phase == .connected && automaticMediaToken == generation && inbox.voice(for: key) == voice
        }
        if let data = await AccountMediaCache.shared.load(disk, format: "voice", maximum: 16 * 1024 * 1024),
           (encoded ? VoiceWave.acceptsEncoded(data) : VoiceWave.accepts(data)) {
            guard valid() else { throw NativeIssue.unavailable }
            if !encoded { cacheAutomaticMedia(.init(key: key, offer: .voice(voice, bytes: reservation ?? 1)), copy: .voice(data)) }
            return data
        }
        guard valid(), reservation == nil || (!syncing && !hasBlockingScopedSend) else { throw NativeIssue.unavailable }
        let tracked = reservation == nil ? trackDownload(encoded ? .encodedVoice(key) : .media(.init(key: key, kind: .voice))) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        activeScopedSends += 1
        if reservation != nil { activeAutomaticMediaFetches += 1 }
        defer {
            if reservation != nil { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        var control: [String: Any] = ["media": pictureLookup(key, packet: packet)]
        if let reservation { control["reservation"] = reservation }
        if encoded { control["encoded"] = true }
        let data = try await observeDownloadFailure(tracked) {
            try await owner.fetchMedia(control, kind: encoded ? .encodedVoice : .voice)
        }
        guard permits(), current(owner, request), phase == .connected, self.inbox === inbox,
              inbox.voice(for: key) == voice, !Task.isCancelled,
              (encoded ? VoiceWave.acceptsEncoded(data) : VoiceWave.accepts(data)) else { throw NativeIssue.unavailable }
        guard valid() else { throw NativeIssue.unavailable }
        if !encoded {
            clearAutomaticIssue(key, kind: .voice)
            cacheAutomaticMedia(.init(key: key, offer: .voice(voice, bytes: reservation ?? 1)), copy: .voice(data))
        }
        await AccountMediaCache.shared.save(disk, data: data, format: "voice")
        guard valid() else { throw NativeIssue.unavailable }
        verifiedForTasks = true
        return data
    }

    func submitVoice(_ intent: VoiceSubmission) async -> TextSubmissionOutcome {
        await submitVoice(intent, permitted: { intent.delivery.mcpVoicePart == nil })
    }

    private func submitVoice(_ intent: VoiceSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link,
              inbox?.ownsPendingVoice(intent) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call({ () -> [String: Any] in
                var control: [String: Any] = [
                    "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                    "created_at": intent.delivery.createdAt, "account": account,
                    "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient
                ]
                if let qid = intent.quoteServerID, !qid.isEmpty, let qts = intent.quoteCreatedAt, qts > 0 {
                    control["quote_server_id"] = qid
                    control["quote_created_at"] = qts
                    if let qbody = intent.quoteBody, !qbody.isEmpty,
                       let qpartial = intent.quotePartialText, !qpartial.isEmpty {
                        control["quote_body"] = qbody
                        control["quote_partial_text"] = qpartial
                    }
                }
                return control
            }(), binary: .voice(intent.voice))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    /// One extra attempt for user-initiated sticker reads only, never for
    /// automatic reads which have already reserved a single bounded transfer.
    private func fetchStickerMedia(_ control: [String: Any], owner: NativeLink,
                                   allowRetry: Bool, permits: () -> Bool) async throws -> Data {
        guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
        do {
            return try await owner.fetchMedia(control, kind: .sticker)
        } catch let first as StickerReadFailure where allowRetry && first.issue.shouldRetry {
            try await Task.sleep(for: .milliseconds(600))
            guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
            do { return try await owner.fetchMedia(control, kind: .sticker) }
            catch let last as StickerReadFailure {
                throw StickerReadFailure(issue: last.issue, attempts: Array((first.attempts + last.attempts).suffix(32)))
            }
        }
    }

    func previewStickerThumbnail(_ key: MessageKey, reservation: UInt64? = nil, quoted: Bool = false,
                                 recoverLength: Bool = false, permits: () -> Bool = { true },
                                 display: (PicturePresentation) -> Void = { _ in }) async throws -> PicturePresentation {
        guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
        if reservation == nil {
            if !quoted, let cached = cachedMedia(key, kind: .stickerThumbnail),
               case .preview(let still) = cached.copy { display(still); return still }
            let slot = AutomaticMediaItem.Slot(key: key, kind: .stickerThumbnail)
            if !quoted, automaticMediaActivity.isActive(slot), let same = automaticMediaTask {
                await same.value
                guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
                if let cached = cachedMedia(key, kind: .stickerThumbnail), case .preview(let still) = cached.copy {
                    display(still)
                    return still
                }
            }
            await yieldAutomaticMedia()
        }
        func source(_ store: DemoStore) -> AttachedSticker? {
            quoted ? store.quotedMedia(for: key)?.sticker : store.sticker(for: key)
        }
        guard permits(), !Task.isCancelled, phase == .connected, appInForeground else {
            throw StickerDownloadIssue.cancelled
        }
        guard reservation == nil || (!syncing && !hasBlockingScopedSend) else { throw StickerDownloadIssue.busy }
        guard let owner = link, let inbox, let sticker = source(inbox), sticker.isValid,
              let packet = sticker.thumbnailPacket ?? sticker.protectedPacket else { throw StickerDownloadIssue.noSource }
        guard !recoverLength || reservation == nil else { throw StickerDownloadIssue.integrity }
        let kind = recoverLength ? "sticker_recovery" : "sticker_thumbnail"
        guard let cap = prefetchReservation(kind, key: key, packet: packet, limit: reservation) else {
            throw StickerDownloadIssue.noSource
        }
        guard reservation == nil || reservation == cap else { throw StickerDownloadIssue.integrity }
        let disk = accountMediaSlot(key, "sticker-thumbnail", packet, quoted: quoted)
        let request = lease, generation = automaticMediaToken
        func valid() -> Bool {
            permits() && !Task.isCancelled && current(owner, request) && self.inbox === inbox && appInForeground &&
                phase == .connected && automaticMediaToken == generation && source(inbox) == sticker
        }
        if let restored = await cachedPresentation(disk) {
            guard valid() else { throw StickerDownloadIssue.cancelled }
            if !quoted {
                cacheAutomaticMedia(.init(key: key, offer: .stickerThumbnail(sticker, bytes: cap)), copy: .preview(restored))
            }
            display(restored)
            return restored
        }
        guard valid(), reservation == nil || (!syncing && !hasBlockingScopedSend) else { throw StickerDownloadIssue.cancelled }
        let tracked = reservation == nil ? trackDownload(.attachment(key, kind: .stickerThumbnail, quoted: quoted)) : nil
        var verified = false
        defer { finishDownload(tracked, completed: verified) }
        activeScopedSends += 1
        if reservation != nil { activeAutomaticMediaFetches += 1 }
        defer {
            if reservation != nil { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        let data = try await observeDownloadFailure(tracked) {
            try await fetchStickerMedia(
                ["media": pictureLookup(key, packet: packet), "preview": true, "reservation": cap,
                 "recover_length": recoverLength],
                owner: owner, allowRetry: reservation == nil && !recoverLength
            ) {
                permits() && self.current(owner, request) && self.phase == .connected &&
                    self.inbox === inbox && self.appInForeground && source(inbox) == sticker
            }
        }
        let rendered: PicturePresentation
        do { rendered = try await PicturePreviewPayload.still(data, limited: false).presentation() }
        catch { throw Task.isCancelled ? StickerDownloadIssue.cancelled : StickerDownloadIssue.format }
        guard permits(), current(owner, request), phase == .connected, self.inbox === inbox, appInForeground,
              source(inbox) == sticker, !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
        guard valid() else { throw StickerDownloadIssue.cancelled }
        if !quoted {
            clearAutomaticIssue(key, kind: .stickerThumbnail)
            cacheAutomaticMedia(.init(key: key, offer: .stickerThumbnail(sticker, bytes: cap)), copy: .preview(rendered))
        }
        display(rendered)
        await storePresentation(.still(data, limited: false), at: disk)
        guard valid() else { throw StickerDownloadIssue.cancelled }
        verified = true
        return rendered
    }

    func downloadSticker(_ key: MessageKey, reservation: UInt64? = nil, quoted: Bool = false,
                         permits: () -> Bool = { true }) async throws -> Data {
        guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
        func source(_ store: DemoStore) -> AttachedSticker? {
            quoted ? store.quotedMedia(for: key)?.sticker : store.sticker(for: key)
        }
        if reservation == nil {
            if !quoted, let cached = cachedMedia(key, kind: .sticker), case .sticker(let bytes) = cached.copy { return bytes }
            let slot = AutomaticMediaItem.Slot(key: key, kind: .sticker)
            if !quoted, automaticMediaActivity.isActive(slot), let same = automaticMediaTask {
                await same.value
                guard permits(), !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
                if let cached = cachedMedia(key, kind: .sticker), case .sticker(let bytes) = cached.copy { return bytes }
            }
            await yieldAutomaticMedia()
        }
        guard permits(), !Task.isCancelled, phase == .connected, appInForeground else {
            throw StickerDownloadIssue.cancelled
        }
        guard reservation == nil || (!syncing && !hasBlockingScopedSend) else { throw StickerDownloadIssue.busy }
        guard let owner = link, let inbox, let sticker = source(inbox), sticker.isValid,
              let packet = sticker.protectedPacket, let digest = sticker.digest else { throw StickerDownloadIssue.noSource }
        if !quoted, let cached = await restoreVerifiedStickerAnimation(key, in: inbox) {
            guard permits(), !Task.isCancelled, source(inbox) == sticker else { throw StickerDownloadIssue.cancelled }
            return cached
        }
        if let expectedLen = prefetchReservation("sticker_length", key: key, packet: packet),
           let tileHit = StickerTileLoader.shared.cachedBytes(id: digest),
           UInt64(tileHit.count) == expectedLen,
           AttachedSticker.identity(tileHit) == digest {
            if !quoted, let cache = try? VerifiedStickerCache.appCache(account: account) {
                try? cache.save(tileHit, key: key, digest: digest, length: expectedLen)
            }
            guard permits(), !Task.isCancelled, source(inbox) == sticker else { throw StickerDownloadIssue.cancelled }
            return tileHit
        }
        let quotedDisk = accountMediaSlot(key, "sticker-original", packet, quoted: true)
        let cacheOwner = lease, cacheGeneration = automaticMediaToken
        if quoted, let cached = await AccountMediaCache.shared.loadByContent(digest: digest, intoSlot: quotedDisk, format: "sticker",
                                                                             maximum: StickerFrames.receiveLimit),
           AttachedSticker.identity(cached) == digest,
           prefetchReservation("sticker_length", key: key, packet: packet) == UInt64(cached.count) {
            guard permits(), !Task.isCancelled, lease == cacheOwner, automaticMediaToken == cacheGeneration,
                  self.inbox === inbox, self.link === owner, appInForeground, phase == .connected,
                  source(inbox) == sticker else { throw StickerDownloadIssue.cancelled }
            return cached
        }
        guard permits(), !Task.isCancelled, phase == .connected, self.inbox === inbox,
              self.link === owner, source(inbox) == sticker else { throw StickerDownloadIssue.cancelled }
        guard reservation == nil || (!syncing && !hasBlockingScopedSend) else { throw StickerDownloadIssue.busy }
        let stickerFlightKey = "\(account)|\(digest)"
        if let existing = inFlightStickers[stickerFlightKey] {
            let shared = try await existing.value
            guard permits(), !Task.isCancelled, current(owner, lease), phase == .connected,
                  self.inbox === inbox, appInForeground, source(inbox) == sticker else { throw StickerDownloadIssue.cancelled }
            if !quoted {
                clearAutomaticIssue(key, kind: .sticker)
                cacheAutomaticMedia(.init(key: key, offer: .sticker(sticker, bytes: UInt64(shared.count))), copy: .sticker(shared))
            }
            return shared
        }
        let generation = automaticMediaToken
        let tracked = reservation == nil ? trackDownload(.attachment(key, kind: .sticker, quoted: quoted)) : nil
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        let request = lease
        activeScopedSends += 1
        if reservation != nil { activeAutomaticMediaFetches += 1 }
        defer {
            if reservation != nil { activeAutomaticMediaFetches -= 1 }
            activeScopedSends -= 1
        }
        let fetchTask = Task<Data, Error> {
            var control: [String: Any] = ["media": pictureLookup(key, packet: packet)]
            if let reservation { control["reservation"] = reservation }
            let data = try await observeDownloadFailure(tracked) {
                try await fetchStickerMedia(control, owner: owner, allowRetry: reservation == nil) {
                    self.current(owner, request) && self.phase == .connected &&
                        self.inbox === inbox && self.appInForeground && source(inbox) == sticker
                }
            }
            guard AttachedSticker.identity(data) == digest else { throw StickerDownloadIssue.integrity }
            StickerTileLoader.shared.cacheVerifiedBytes(id: digest, bytes: data)
            return data
        }
        inFlightStickers[stickerFlightKey] = fetchTask
        defer { inFlightStickers.removeValue(forKey: stickerFlightKey) }
        let data = try await fetchTask.value
        guard permits(), current(owner, request), phase == .connected, self.inbox === inbox, appInForeground,
              source(inbox) == sticker, !Task.isCancelled else { throw StickerDownloadIssue.cancelled }
        guard AttachedSticker.identity(data) == digest else { throw StickerDownloadIssue.integrity }
        if !quoted, automaticMediaToken == generation,
           let length = prefetchReservation("sticker_length", key: key, packet: packet),
           let cache = try? VerifiedStickerCache.appCache(account: account) {
            try? cache.save(data, key: key, digest: digest, length: length)
        }
        if !quoted {
            clearAutomaticIssue(key, kind: .sticker)
            cacheAutomaticMedia(.init(key: key, offer: .sticker(sticker, bytes: UInt64(data.count))), copy: .sticker(data))
        } else if automaticMediaToken == generation {
            await AccountMediaCache.shared.save(quotedDisk, data: data, format: "sticker")
            guard permits(), !Task.isCancelled, current(owner, request), automaticMediaToken == generation,
                  self.inbox === inbox, appInForeground, phase == .connected, source(inbox) == sticker
            else { throw StickerDownloadIssue.cancelled }
        }
        verifiedForTasks = true
        return data
    }

    /// Work on one reviewed source at a time. Media download and staging are
    /// read-only; there is no upload until the store has journaled this part.
    func prepareForwardAsset(_ item: ReviewedForwardItem, review: MessageForwardReview, store: DemoStore,
                             scope: UUID, allowed: () -> Bool) async -> ForwardAsset? {
        guard let index = review.items.firstIndex(of: item), let media = item.media, review.mode == .separate,
              interactiveSendScope(store: store) == scope, let owner = link else { return nil }
        func current() -> Bool {
            allowed() && !Task.isCancelled && foregroundInboxScope(store: store) == scope && link === owner &&
                store.permitsMessageForward(review, part: index)
        }
        guard current(), item.mediaAvailable(account: review.account, mode: .separate) else { return nil }
        do {
            let asset: ForwardAsset
            switch media.kind {
            case .sticker:
                let data = try await downloadSticker(item.key, permits: current)
                guard current(), AttachedSticker.identity(data) == media.digest else { return nil }
                asset = .sticker(try await OutgoingSticker.prepare(data))
            case .file:
                guard let file = store.file(for: item.key), file.name == media.name,
                      PrivateMessageCodec.id(for: file.name) == nil else { return nil }
                let staging = try AttachmentStaging(file: file)
                try await downloadFile(item.key, into: staging, permits: current)
                guard current(), let verified = staging.keepableOriginal?.receipt, staging.matches(verified) else { return nil }
                let copy = try await Task.detached(priority: .userInitiated) {
                    try PickedOutgoingFile.read(staging.url, allowDisk: true)
                }.value
                guard copy.sha256 == verified.sha256, copy.summary.byteCount == verified.byteCount else { return nil }
                asset = .file(copy)
            case .video:
                guard let movie = store.video(for: item.key), let source = movie.copies.first(where: { $0.kind == .original }) ?? movie.copies.first(where: { $0.kind == .standard }) else { return nil }
                let staging = try source.makeStaging(allowStandardRepresentation: source.kind == .standard)
                let checked = try await downloadVideo(item.key, copy: source.kind, into: staging, permits: current)
                guard current() else { return nil }
                let copy = try StagedVideo(staging: staging, kind: source.kind, receipt: checked)
                let url = copy.url, name = "original." + checked.format.rawValue
                let input = try await Task.detached(priority: .userInitiated) {
                    try DiskOutgoingFile.stage(url, name: name, minimum: 1, maximum: AttachedVideo.maxReceiveBytes)
                }.value
                guard current(), input.sha256 == checked.file.sha256 else { return nil }
                asset = .video(try await PickedVideo.importStagedMovie(input, original: true).payload)
            case .photo:
                let url: URL, staging: AttachmentStaging, receipt: AttachmentReceipt
                if let original = originalPictureOffer(item.key) {
                    staging = try StagedOriginalPicture.prepare(original)
                    let copy = try await downloadOriginalPicture(item.key, into: staging, permits: current)
                    guard current(), copy.ready, let checked = staging.keepableOriginal?.receipt else { return nil }
                    url = copy.url; receipt = checked
                } else {
                    guard store.picture(for: item.key)?.variants.contains(.standard) == true else { return nil }
                    staging = try AttachmentStaging(name: "standard.part", boundary: .atMost(12 * 1024 * 1024), readable: true)
                    var control: [String:Any] = pictureLookup(item.key, packet: media.packet)
                    control["forward_standard"] = true
                    let generation = receptionGeneration
                    guard !syncing, activeScopedSends == 0 else { return nil }
                    let reply = try await { () async throws -> NativeReply in
                        activeScopedSends += 1; defer { activeScopedSends -= 1 }
                        return try await owner.streamFile(control, into: staging, kind: .originalPicture)
                    }()
                    guard current(), receiving(owner, scope, generation), reply.kind == "verifiedForwardStandard",
                          let checked = reply.verifiedForwardStandard, checked.file.isValid,
                          staging.ready(at: staging.url, confirmedBytes: checked.file.byteCount) else { return nil }
                    url = staging.url; receipt = checked.file
                }
                defer { withExtendedLifetime(staging) {} }
                let photo = try await Task.detached(priority: .userInitiated) {
                    let input = try DiskOutgoingFile.stage(url, name: "photo.jpg", minimum: 1, maximum: OutgoingPicture.maxOriginalBytes)
                    guard receipt.byteCount == input.staging.expectedBytes, receipt.sha256 == input.sha256 else { throw FileChoiceError.changed }
                    return try PickedOriginalPhoto.importStagedImage(input)
                }.value
                guard !photo.firstFrameOnly else { return nil }
                asset = .picture(photo.picture)
            }
            return current() && asset.matches(media) ? asset : nil
        } catch { return nil }
    }

    func submitForwardAsset(_ asset: ForwardAsset, delivery: TextDelivery, review: MessageForwardReview,
                            store: DemoStore, scope: UUID, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitted(), interactiveSendScope(store: store) == scope,
              store.ownsForwardAsset(asset, delivery: delivery, review: review) else { return .notSubmitted }
        func allowed() -> Bool {
            permitted() && foregroundInboxScope(store: store) == scope && store.ownsForwardAsset(asset, delivery: delivery, review: review)
        }
        let to = review.recipient
        switch asset {
        case .file(.ordinary(let v)): return await submitFile(.init(delivery: delivery, file: v, confirmedRecipient: to), permitted: allowed)
        case .file(.disk(let v)): return await submitDiskFile(.init(delivery: delivery, file: v, confirmedRecipient: to), permitted: allowed)
        case .sticker(let v): return await submitSticker(.init(delivery: delivery, sticker: v, confirmedRecipient: to), permitted: allowed)
        case .video(let v): return await submitVideo(.init(delivery: delivery, video: v, confirmedRecipient: to), permitted: allowed)
        case .picture(let v): return await submitPicture(.init(delivery: delivery, picture: v, confirmedRecipient: to), permitted: allowed)
        }
    }

    func submitSticker(_ intent: StickerSubmission) async -> TextSubmissionOutcome {
        await submitSticker(intent, permitted: { intent.delivery.forwardBatch == nil && intent.delivery.mcpStickerDigest == nil })
    }


    private func submitSticker(_ intent: StickerSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link,
              intent.delivery.phase == .submitting, intent.delivery.account == account,
              intent.delivery.recipient == intent.confirmedRecipient,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true, permitted() else { return .notSubmitted }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let receipt = try await owner.call({ () -> [String: Any] in
                var control: [String: Any] = [
                    "operation": intent.delivery.operation, "client_id": intent.delivery.clientID,
                    "created_at": intent.delivery.createdAt, "account": account,
                    "recipient": intent.delivery.recipient, "confirmed_recipient": intent.confirmedRecipient
                ]
                if let qid = intent.quoteServerID, !qid.isEmpty, let qts = intent.quoteCreatedAt, qts > 0 {
                    control["quote_server_id"] = qid
                    control["quote_created_at"] = qts
                    if let qbody = intent.quoteBody, !qbody.isEmpty,
                       let qpartial = intent.quotePartialText, !qpartial.isEmpty {
                        control["quote_body"] = qbody
                        control["quote_partial_text"] = qpartial
                    }
                }
                return control
            }(), binary: .sticker(intent.sticker))
            switch receipt.kind {
            case "accepted": return receipt.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func submitLink(_ intent: LinkSubmission) async -> TextSubmissionOutcome {
        await submitLink(intent, permitted: { true })
    }

    #if os(iOS)
    #endif

    private func submitLink(_ intent: LinkSubmission, permitted: () -> Bool) async -> TextSubmissionOutcome {
        guard permitsOrdinaryMessage(to: intent.confirmedRecipient), !Task.isCancelled, phase == .connected, let owner = link, !syncing,
              intent.card.canSend, let title = intent.card.title, let url = intent.card.url,
              inbox?.ownsPendingLink(intent) == true,
              inbox?.canMessageIdentity(intent.confirmedRecipient) == true,
              permitted() else { return .notSubmitted }
        let payload: [String: Any]
        if intent.card.kind == .music, let music = intent.card.music {
            var card: [String: Any] = [
                "subtype": music.subtype,
                "title": title,
                "url": url,
            ]
            if let v = music.singer { card["singer"] = v }
            if let v = music.album { card["album"] = v }
            if let v = music.coverURL { card["cover_url"] = v }
            if let v = music.dataURL { card["data_url"] = v }
            if let v = music.lowDataURL { card["low_data_url"] = v }
            if let v = music.lowURL { card["low_url"] = v }
            if let v = music.appID { card["app_id"] = v }
            if let v = music.appName { card["app_name"] = v }
            if let v = music.mid { card["mid"] = v }
            if let v = music.durationMS { card["duration_ms"] = v }
            if let v = music.genre { card["genre"] = v }
            if let v = music.issueDate { card["issue_date"] = v }
            if let v = music.identification { card["identification"] = v }
            if let v = music.extInfo { card["ext_info"] = v }
            if let v = music.lyric { card["lyric"] = v }
            if let v = music.mvObjectID { card["mv_object_id"] = v }
            if let v = music.mvNonceID { card["mv_nonce_id"] = v }
            if let v = music.mvMakerNickname { card["mv_maker_nickname"] = v }
            if let v = music.mvOperationURL { card["mv_operation_url"] = v }
            payload = [
                "action": "send_music_card", "operation": intent.delivery.operation,
                "client_id": intent.delivery.clientID, "created_at": intent.delivery.createdAt,
                "account": account, "recipient": intent.delivery.recipient,
                "confirmed_recipient": intent.confirmedRecipient, "card": card
            ]
        } else {
            var card: [String: Any] = ["title": title, "url": url]
            if let summary = intent.card.summary { card["summary"] = summary }
            if let thumbnail = intent.card.thumbnailURL { card["thumbnail_url"] = thumbnail }
            payload = [
                "action": "send_share", "operation": intent.delivery.operation,
                "client_id": intent.delivery.clientID, "created_at": intent.delivery.createdAt,
                "account": account, "recipient": intent.delivery.recipient,
                "confirmed_recipient": intent.confirmedRecipient, "card": card
            ]
        }
        activeScopedSends += 1
        defer { activeScopedSends -= 1 }
        do {
            let result = try await owner.call(payload)
            switch result.kind {
            case "accepted": return result.serverID.map(TextSubmissionOutcome.accepted) ?? .needsReview
            case "rejected": return .rejected
            case "not_submitted": return .notSubmitted
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    func reconcileStickerLibrary(_ owner: NativeLink, inbox: DemoStore,
                                         request: UUID, generation: UInt64) async -> Bool {
        guard receiving(owner, request, generation), self.inbox === inbox else { return false }
        let reply = try? await owner.call(["action":"sticker_library", "generation":generation,
                                           "query":["command":"reconcile"]])
        guard let reply, receiving(owner, request, generation), self.inbox === inbox,
              acceptsRead(reply, owner: owner, request: request),
              reply.kind == "library", let result = reply.library, result.isValid,
              result.saved != nil, result.packs != nil, result.addedFeed == true, result.complete == true
        else { return false }
        if !libraryMutationRunning {
            try? stickerJournal().reconcile(result)
            refreshedStickerLibrary = result
            stickerLibraryUpdate = UUID()
            return true
        }
        return false
    }

    private func stickerJournal() throws -> StickerLibraryJournal {
        if let libraryJournal { return libraryJournal }
        let inboxFile = try DiskInbox.appSupport(for: account)
        let path = inboxFile.url.deletingPathExtension().appendingPathExtension("stickers-journal.json")
        let journal = try StickerLibraryJournal(account: account, disk: DiskInbox(url: path),
                                                database: SQLiteInbox(legacy: inboxFile))
        libraryJournal = journal
        return journal
    }

    func stickerLibrary(_ query: [String: Any], permitted: () -> Bool = { true }) async throws -> StickerLibraryResult {
        guard phase == .connected, let owner = link, permitted() else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call(["action": "sticker_library", "query": query])
        guard permitted(), acceptsRead(reply, owner: owner, request: request) else { throw NativeIssue.unavailable }
        if reply.kind == "error", reply.error == "sticker_library_rejected",
           let code = reply.stickerServiceCode, code != 0 {
            throw StickerLibraryReadIssue.serviceRejected(code)
        }
        guard reply.kind == "library", let record = reply.library, record.isValid else { throw NativeIssue.unavailable }
        // The Rust reply only exposes complete Saved and Added snapshots.
        if !libraryMutationRunning { try? stickerJournal().reconcile(record) }
        return record
    }

    func librarySticker(id: String, pack: String? = nil, permitted: () -> Bool = { true }) async throws -> Data {
        guard phase == .connected, let owner = link, AttachedSticker.validDigest(id), permitted() else { throw NativeIssue.unavailable }
        let slotKey = MessageKey(threadID: "__sticker_library__", serverOrLocalID: id)
        let diskSlot = AccountMediaCache.Slot(account: account, key: slotKey, variant: "sticker-library-\(id)", packet: Data(id.utf8))
        if let cached = await AccountMediaCache.shared.loadPersistent(diskSlot, format: "sticker", maximum: StickerFrames.receiveLimit) {
            return cached
        }
        let request = lease
        var query: [String: Any] = ["id":id]
        if let pack { query["pack"] = pack }
        let bytes = try await owner.fetchMedia(query, kind: .librarySticker)
        guard current(owner, request), phase == .connected, !Task.isCancelled, permitted(),
              !bytes.isEmpty, bytes.count <= StickerFrames.receiveLimit else { throw NativeIssue.unavailable }
        await AccountMediaCache.shared.savePersistent(diskSlot, data: bytes, format: "sticker")
        return bytes
    }

    func libraryPackIcon(pack: String, permitted: () -> Bool = { true }) async throws -> Data {
        guard phase == .connected, let owner = link, StickerLibraryEdit.validPack(pack), permitted() else {
            throw NativeIssue.unavailable
        }
        let slotKey = MessageKey(threadID: "__sticker_library__", serverOrLocalID: "icon-\(pack)")
        let diskSlot = AccountMediaCache.Slot(account: account, key: slotKey, variant: "sticker-pack-icon-\(pack)", packet: Data(pack.utf8))
        if let cached = await AccountMediaCache.shared.loadPersistent(diskSlot, format: "sticker", maximum: StickerFrames.receiveLimit) {
            return cached
        }
        let request = lease
        let query: [String: Any] = [
            "id": String(repeating: "0", count: 32),
            "pack": pack,
            "pack_icon": true,
        ]
        let bytes = try await owner.fetchMedia(query, kind: .librarySticker)
        guard current(owner, request), phase == .connected, !Task.isCancelled, permitted(), !bytes.isEmpty else {
            throw NativeIssue.unavailable
        }
        await AccountMediaCache.shared.savePersistent(diskSlot, data: bytes, format: "sticker")
        return bytes
    }

    func changeStickerLibrary(_ edit: StickerLibraryEdit, original: MessageKey? = nil) async -> StickerLibraryOutcome {
        await submitStickerLibraryEdit(edit, original: original, expected: nil, reviewed: nil, permitted: { true }).0
    }


    private func submitStickerLibraryEdit(_ edit: StickerLibraryEdit, original: MessageKey?, expected: [String]?,
                                          reviewed: String?, permitted: () -> Bool) async
        -> (StickerLibraryOutcome, StickerLibraryResult?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              edit.isValid, permitted() else { return (.notSubmitted, nil) }
        let request = lease
        var query: [String: Any]
        switch edit {
        case .save(let id):
            guard let original, let item = inbox?.sticker(for: original), item.digest == id,
                  let packet = item.protectedPacket else { return (.notSubmitted, nil) }
            query = ["command":"save_received", "id":id, "thread":original.threadID,
                     "server_id":original.serverOrLocalID, "packet":packet.base64EncodedString()]
        case .remove(let id):
            query = ["command":"remove_saved", "id":id]
        case .move(let id, let anchor):
            query = ["command":"move_saved", "id":id]
            if let anchor { query["anchor"] = anchor }
        case .pack(let id, let added):
            query = ["command":"set_pack", "pack":id, "added":added]
        case .archive:
            return (.notSubmitted, nil)
        }
        if let expected { query["expected_order"] = expected }
        guard let journal = try? stickerJournal(), permitted() else { return (.notSubmitted, nil) }
        if let reviewed, let existing = journal.reviewedReceipt(reviewed) {
            return (existing.edit == edit ? existing.outcome : .notSubmitted, nil)
        }
        if journal.hasPending(edit) { return (.needsReview, nil) }
        guard let record = try? journal.begin(edit, reviewedOperation: reviewed) else { return (.notSubmitted, nil) }
        query["operation"] = record.operation
        libraryMutationRunning = true
        activeScopedSends += 1
        defer {
            libraryMutationRunning = false
            activeScopedSends -= 1
        }
        do {
            let reply = try await owner.call(["action":"sticker_library", "query":query])
            guard current(owner, request), phase == .connected, reply.kind == "library",
                  let result = reply.library, result.isValid, let outcome = result.mutation else { return (.needsReview, nil) }
            if outcome == .accepted && !edit.verified(by: result) { return (.needsReview, nil) }
            try journal.finish(record, with: outcome, result: result)
            return (outcome, result)
        } catch { return (.needsReview, nil) }
    }

    func savePreparedSticker(_ sticker: OutgoingSticker) async -> StickerLibraryOutcome {
        await submitPreparedSticker(sticker, reviewed: nil, permitted: { true }).0
    }

    private func submitPreparedSticker(_ sticker: OutgoingSticker, reviewed: String?, permitted: () -> Bool) async
        -> (StickerLibraryOutcome, StickerLibraryResult?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              permitted(), let journal = try? stickerJournal() else { return (.notSubmitted, nil) }
        let request = lease
        let edit = StickerLibraryEdit.save(sticker.id)
        if let reviewed, let existing = journal.reviewedReceipt(reviewed) {
            return (existing.edit == edit ? existing.outcome : .notSubmitted, nil)
        }
        if journal.hasPending(edit) { return (.needsReview, nil) }
        guard permitted(), let record = try? journal.begin(edit, reviewedOperation: reviewed)
        else { return (.notSubmitted, nil) }
        libraryMutationRunning = true
        activeScopedSends += 1
        defer {
            libraryMutationRunning = false
            activeScopedSends -= 1
        }
        do {
            let reply = try await owner.call(["operation": record.operation, "id": sticker.id],
                                             binary: .savePreparedSticker(sticker))
            guard current(owner, request), phase == .connected, reply.kind == "library",
                  let result = reply.library, result.isValid, let outcome = result.mutation else { return (.needsReview, nil) }
            if outcome == .accepted && !edit.verified(by: result) { return (.needsReview, nil) }
            try journal.finish(record, with: outcome, result: result)
            return (outcome, result)
        } catch { return (.needsReview, nil) }
    }

    func cachedStickerPack(_ pack: String) async -> StickerPackBundle? {
        guard phase == .connected, let owner = link, let cache = try? StickerPackCache.appCache(account: account) else { return nil }
        let request = lease
        let loaded = try? await Task.detached { try cache.load(pack) }.value
        guard current(owner, request), phase == .connected, !Task.isCancelled, let loaded else { return nil }
        if !libraryMutationRunning, let entry = try? stickerJournal().confirmedArchive(loaded) {
            await releaseStickerPack(entry, pack: pack, owner: owner, lease: request)
        }
        guard current(owner, request), phase == .connected else { return nil }
        return loaded
    }

    func removeCachedStickerPack(_ pack: String) async -> Bool {
        guard phase == .connected, let owner = link, !libraryMutationRunning,
              let cache = try? StickerPackCache.appCache(account: account) else { return false }
        let request = lease
        libraryMutationRunning = true
        defer { libraryMutationRunning = false }
        do {
            try await Task.detached { try cache.remove(pack) }.value
            return current(owner, request)
        } catch { return false }
    }

    func downloadStickerPack(_ pack: String, restoreAdded: Bool = false) async -> (StickerPackDownloadStatus, StickerPackBundle?) {
        guard phase == .connected, let owner = link, !libraryMutationRunning, !syncing, !Task.isCancelled,
              StickerLibraryEdit.validArchivePack(pack), let journal = try? stickerJournal(),
              let cache = try? StickerPackCache.appCache(account: account) else { return (.notSubmitted, nil) }
        let request = lease
        let pending = journal.pendingArchive(pack)
        let edit = StickerLibraryEdit.archive(pack)
        if (restoreAdded && pending != nil) || (pending == nil && journal.hasPending(edit)) {
            return (.needsReview, nil)
        }
        // A restore never starts or resumes a locator-based acquisition job.
        let readOnly = restoreAdded
        let entry: StickerLibraryJournal.Record?
        if readOnly {
            entry = nil
        } else {
            guard let mutatingEntry = pending ?? (try? journal.begin(edit)) else { return (.notSubmitted, nil) }
            entry = mutatingEntry
        }
        let operation = entry?.operation ?? UUID().uuidString.lowercased()
        // The generic retry task is for retained acquisitions, not restores.
        let tracked = readOnly ? nil : trackDownload(.stickerPack(pack))
        var verifiedForTasks = false
        defer { finishDownload(tracked, completed: verifiedForTasks) }
        libraryMutationRunning = true
        activeScopedSends += 1
        defer { libraryMutationRunning = false; activeScopedSends -= 1 }
        do {
            let wire = try await owner.fetchMedia(["pack": pack, "operation": operation,
                                                   "resume": pending != nil, "restore_only": readOnly], kind: .packArchive)
            let account = account
            let bundle = try await Task.detached { try StickerPackBundle.parse(wire, account: account, pack: pack) }.value
            guard current(owner, request), phase == .connected, !Task.isCancelled,
                  bundle.operation == operation else { return (readOnly ? .notSubmitted : .needsReview, nil) }
            switch bundle.status {
            case .ready:
                do { try await Task.detached { try cache.install(bundle) }.value }
                catch { return (readOnly ? .notSubmitted : .resumeAvailable, nil) }
                guard current(owner, request), phase == .connected else { return (readOnly ? .notSubmitted : .needsReview, nil) }
                if let entry {
                    guard try journal.confirmedArchive(bundle) == entry else { return (.needsReview, nil) }
                    await releaseStickerPack(entry, pack: pack, owner: owner, lease: request)
                    guard current(owner, request), phase == .connected else { return (.needsReview, nil) }
                }
                verifiedForTasks = true
                return (.ready, bundle)
            case .notSubmitted, .rejected:
                // A resumed operation already crossed the acquisition boundary.
                if let entry, pending == nil {
                    try journal.finish(entry, with: bundle.status == .rejected ? .rejected : .notSubmitted)
                }
                return (pending == nil ? bundle.status : .needsReview, nil)
            case .resumeAvailable, .needsReview: return (readOnly ? .notSubmitted : bundle.status, nil)
            }
        } catch { return (readOnly ? .notSubmitted : .needsReview, nil) }
    }

    private func releaseStickerPack(_ entry: StickerLibraryJournal.Record, pack: String, owner: NativeLink, lease request: UUID) async {
        guard current(owner, request) else { return }
        _ = try? await owner.call(["action":"sticker_library",
                                   "query":["command":"finish_archive","pack":pack,"operation":entry.operation]])
    }
}
