import ChatCore
import SwiftUI
import Foundation
import Darwin

private func sysctlString(_ name: String) -> String {
    var size = 0
    guard Darwin.sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buf = [CChar](repeating: 0, count: size)
    guard Darwin.sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "" }
    return String(cString: buf)
}

private func unameTupleString<T>(_ value: T) -> String {
    withUnsafeBytes(of: value) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

private func collectMomentsPlatformContext() -> [String: Any] {
    let info = ProcessInfo.processInfo
    let ver = info.operatingSystemVersion
    let osVersion = "\(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"
    let hwNcpu = UInt32(max(1, info.processorCount))
    let hwModel = sysctlString("hw.model")
    let hwMachine = sysctlString("hw.machine")
    let osBuild = sysctlString("kern.osversion")

    var sysUname = utsname()
    let hasUname = Darwin.uname(&sysUname) == 0
    let kernelSysname = hasUname ? unameTupleString(sysUname.sysname) : "Darwin"
    let kernelNodename = hasUname ? unameTupleString(sysUname.nodename) : ""
    let kernelRelease = hasUname ? unameTupleString(sysUname.release) : ""
    let kernelVersion = hasUname ? unameTupleString(sysUname.version) : ""
    let kernelMachine = hasUname ? unameTupleString(sysUname.machine) : hwMachine

    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    var bootTv = timeval()
    var bootSize = MemoryLayout<timeval>.stride
    let bootSec: UInt64 = (Darwin.sysctl(&mib, UInt32(mib.count), &bootTv, &bootSize, nil, 0) == 0 && bootTv.tv_sec > 0)
        ? UInt64(bootTv.tv_sec) : 0

    let installKey = "fp.firstinstalltime"
    var firstInstall = UserDefaults.standard.integer(forKey: installKey)
    if firstInstall <= 0 {
        firstInstall = max(1, Int(Date().timeIntervalSince1970))
        UserDefaults.standard.set(firstInstall, forKey: installKey)
    }

    let language = Locale.current.language.languageCode?.identifier ?? "zh"
    let country = Locale.current.region?.identifier ?? "CN"
    let bundleId = Bundle.main.bundleIdentifier ?? "dev.agentwechat.xiaomei"
    let bundleName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "LiteTalk"
    let bundleVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ?? ""
    let hostName = kernelNodename.isEmpty ? info.hostName : kernelNodename

    return [
        "osVersion": osVersion,
        "osBuild": osBuild,
        "hwModel": hwModel,
        "hwMachine": hwMachine,
        "hwNcpu": hwNcpu,
        "hostName": hostName,
        "language": language,
        "country": country,
        "bundleId": bundleId,
        "bundleName": bundleName,
        "bundleVersion": bundleVersion,
        "appSupportPath": appSupport,
        "ethernetMac": "",
        "firstInstallTime": UInt64(firstInstall),
        "bootTimeSec": bootSec,
        "kernelSysname": kernelSysname,
        "kernelNodename": kernelNodename,
        "kernelRelease": kernelRelease,
        "kernelVersion": kernelVersion,
        "kernelMachine": kernelMachine,
    ]
}

extension NativeWorkspace {
    func loadMoments(mode: String, force: Bool = false) async throws -> MomentsSnapshot {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let wireMode = (mode == "refresh" && force) ? "force_refresh" : mode
        let reply = try await owner.call(["action":"moments_feed", "generation":receptionGeneration, "mode":wireMode])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
        if let error = reply.momentsReadError, reply.account == account { throw error }
        guard reply.kind == "moments_snapshot",
              let feed = reply.moments, feed.account == account,
              feed.valid else { throw MomentsReadFailure(reason: reply.error ?? "invalid_reply", code: nil) }
        return feed
    }

    func loadUserMoments(username: String, maxId: UInt64 = 0, md5: String = "") async throws -> (page: MomentsUserPageReply, moments: MomentsSnapshot?) {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "moments_user_page",
            "generation": receptionGeneration,
            "username": username,
            "maxId": maxId,
            "md5": md5,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
        if let error = reply.momentsReadError, reply.account == account { throw error }
        guard reply.kind == "moments_user_page", reply.account == account,
              let page = reply.momentsUserPage, page.username == username, page.valid else {
            throw MomentsReadFailure(reason: reply.error ?? "invalid_reply", code: nil)
        }
        let feed = reply.moments.flatMap { $0.account == account && $0.valid ? $0 : nil }
        return (page, feed)
    }

    func syncMomentsInteractions(keyBase64: String) async throws -> MomentsSyncReply {
        guard !Task.isCancelled, phase == .connected, appInForeground || passivePhoneReceive, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "moments_sync",
            "generation": receptionGeneration,
            "key": keyBase64,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
        if let error = reply.momentsReadError, reply.account == account { throw error }
        guard reply.kind == "moments_sync", reply.account == account,
              let sync = reply.momentsSync else {
            throw MomentsReadFailure(reason: reply.error ?? "invalid_reply", code: nil)
        }
        return sync
    }

    func loadMomentDetail(postId: String) async throws -> MomentPost {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "moments_detail",
            "generation": receptionGeneration,
            "post": postId,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
        if let error = reply.momentsReadError, reply.account == account { throw error }
        guard reply.kind == "moments_detail", reply.account == account,
              let post = reply.momentPost, post.id == postId, post.valid else {
            throw MomentsReadFailure(reason: reply.error ?? "invalid_reply", code: nil)
        }
        return post
    }

    func probeMomentDetail(postId: String) async throws -> (post: MomentPost?, moments: MomentsSnapshot?, deleted: Bool) {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "moments_detail",
            "generation": receptionGeneration,
            "post": postId,
        ])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled else { throw NativeIssue.unavailable }
        if reply.momentsReadError != nil, reply.account == account {
            let feed = reply.moments.flatMap { $0.account == account && $0.valid ? $0 : nil }
            let deleted = reply.momentDeleted == true
                || reply.momentsReadError?.reason == "post_deleted"
                || reply.momentsReadError?.reason == "service_rejected"
            return (nil, feed, deleted)
        }
        guard reply.kind == "moments_detail", reply.account == account,
              let post = reply.momentPost, post.id == postId, post.valid else {
            throw MomentsReadFailure(reason: reply.error ?? "invalid_reply", code: nil)
        }
        let feed = reply.moments.flatMap { $0.account == account && $0.valid ? $0 : nil }
        let deleted = reply.momentDeleted == true || post.remoteDeleted == true
        return (post, feed, deleted)
    }

    func momentRecord(id: String, restoring: String? = nil) async throws -> String? {
        guard !Task.isCancelled, phase == .connected, appInForeground, let owner = link,
              receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        var payload: [String: Any] = ["action":"moments_record", "generation":receptionGeneration, "id":id]
        if let restoring { payload["record"] = restoring }
        let reply = try await owner.call(payload)
        guard acceptsRead(reply, owner: owner, request: request), reply.account == account,
              reply.kind == (restoring == nil ? "moments_record" : "moments_restored") else { throw NativeIssue.invalidReply }
        if restoring == nil, reply.momentsRecord == nil { throw NativeIssue.invalidReply }
        return reply.momentsRecord
    }

    func restoreMomentRecord(id: String, sealed: String) async throws -> MomentPost? {
        guard !Task.isCancelled, phase == .connected, appInForeground, let owner = link,
              receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call([
            "action": "moments_record",
            "generation": receptionGeneration,
            "id": id,
            "record": sealed,
        ])
        guard acceptsRead(reply, owner: owner, request: request), reply.account == account,
              reply.kind == "moments_restored" else { throw NativeIssue.invalidReply }
        return reply.momentPost.flatMap { $0.valid ? $0 : nil }
    }

    func momentRawXML(postId: String) async -> String? {
        guard !Task.isCancelled, phase == .connected, appInForeground, let owner = link,
              receptionGeneration != 0 else { return nil }
        let request = lease
        guard let reply = try? await owner.call([
            "action": "moment_raw_xml",
            "generation": receptionGeneration,
            "post": postId,
        ]),
        acceptsRead(reply, owner: owner, request: request),
        reply.account == account,
        reply.kind == "moment_raw_xml" else { return nil }
        return reply.rawXML
    }

    func submitMoment(
        post: MomentPost,
        kind: String,
        content: String,
        comment: Int32?,
        replyCommentId: Int32? = nil,
        replyUsername: String? = nil,
        operation: UUID
    ) async throws -> NativeReply {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData, post.valid,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        var intent: [String: Any] = ["account":account, "operation":operation.uuidString.lowercased(),
                                    "post":post.id, "version":post.version, "kind":kind, "content":content]
        if let comment { intent["comment"] = comment }
        if let replyCommentId, let replyUsername, !replyUsername.isEmpty {
            intent["reply_comment_id"] = replyCommentId
            intent["reply_username"] = replyUsername
        }
        let reply = try await owner.call(["action":"moments_submit", "generation":receptionGeneration, "intent":intent])
        guard acceptsRead(reply, owner: owner, request: request), reply.account == account,
              let result = reply.momentsOutcome, result.post == post.id,
              result.operation == operation.uuidString.lowercased() else { throw NativeIssue.invalidReply }
        return reply
    }

    func forgetMoment(id: String) async throws -> MomentsSnapshot {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let request = lease
        let reply = try await owner.call(["action":"moments_forget", "generation":receptionGeneration, "id":id])
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled,
              reply.kind == "moments_snapshot", let feed = reply.moments,
              feed.account == account, feed.valid else { throw NativeIssue.invalidReply }
        return feed
    }

    func publishMoment(
        draft: MomentDraft,
        operation: UUID,
        clientId: String,
        signal: FileTransferSignal? = nil
    ) async throws -> NativeReply {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        guard case .ready(let mediaKind) = draft.validation else { throw NativeIssue.unavailable }
        let request = lease
        var mediaBlobs: [Data] = []
        var videoDuration: UInt32 = 0
        if mediaKind == "images" {
            for item in draft.media {
                if case .image(let picture, _) = item.payload {
                    mediaBlobs.append(picture.jpeg)
                }
            }
        } else if mediaKind == "video" {
            for item in draft.media {
                if case .video(let video) = item.payload {
                    mediaBlobs = [video.movie, video.poster]
                    videoDuration = video.seconds
                    break
                }
            }
        }
        let store = messageInboxForDisplay
        var intent: [String: Any] = [
            "account": account,
            "operation": operation.uuidString.lowercased(),
            "clientId": clientId,
            "visibility": draft.visibility.wireValue,
            "content": draft.text,
            "mediaKind": mediaKind,
            "videoDurationSeconds": videoDuration,
            "platformContext": collectMomentsPlatformContext(),
        ]
        if mediaKind == "share_card", let shareCard = draft.shareCard {
            intent["shareCard"] = shareCard.wireDictionary
        }
        switch draft.visibility {
        case .visibleTo:
            let expanded = draft.visibleUserIDs
                .union(store?.contactIDs(inLabels: draft.visibleTagIDs) ?? [])
                .subtracting([account])
            intent["visibleUsers"] = Array(expanded).sorted()
            intent["visibleTagIds"] = Array(draft.visibleTagIDs).sorted()
        case .hiddenFrom:
            let expanded = draft.hiddenUserIDs
                .union(store?.contactIDs(inLabels: draft.hiddenTagIDs) ?? [])
                .subtracting([account])
            intent["hiddenUsers"] = Array(expanded).sorted()
            intent["hiddenTagIds"] = Array(draft.hiddenTagIDs).sorted()
        case .friends, .onlyMe:
            break
        }
        if draft.visibility != .onlyMe && !draft.remindUserIDs.isEmpty {
            intent["remindUsers"] = Array(draft.remindUserIDs.subtracting([account])).sorted()
        }
        if let loc = draft.location {
            intent["location"] = [
                "city": loc.city,
                "poiName": loc.poiName,
                "poiAddress": loc.poiAddress,
                "country": loc.country,
                "poiAddressName": loc.city,
                "latitude": loc.latitude,
                "longitude": loc.longitude,
                "poiScale": 0.0,
                "poiInfoUrl": "",
                "poiClassifyId": loc.classifyID,
                "poiClassifyType": loc.classifyType,
                "poiClickableStatus": 0,
            ]
        }
        let reply = try await owner.publishMoment(
            ["generation": receptionGeneration, "intent": intent],
            media: mediaBlobs,
            signal: signal
        )
        guard acceptsRead(reply, owner: owner, request: request), reply.account == account,
              let result = reply.momentsPublishOutcome,
              result.operation == operation.uuidString.lowercased() else { throw NativeIssue.invalidReply }
        return reply
    }

    enum MomentPendingReconcileResult {
        case resolved(message: String, publishedPost: MomentPost?, deletedPostID: String?, updatedFeed: MomentsSnapshot?)
        case stillUncertain
    }

    func reconcilePendingMoment(_ record: MomentsPending, ledger: MomentsSubmissionLedger) async -> MomentPendingReconcileResult {
        guard !Task.isCancelled, phase == .connected, appInForeground, canAccessPairingData,
              account == record.account else { return .stillUncertain }
        let owner = account
        let currentLease = lease

        switch record.kind {
        case "delete_post":
            guard let probed = try? await probeMomentDetail(postId: record.post),
                  account == owner, lease == currentLease else { return .stillUncertain }
            if probed.deleted {
                if momentsFeed.account == owner, let current = momentsFeed.snapshot {
                    momentsFeed.snapshot = momentsFeed.retainingHistory(current, removing: [record.post])
                    momentsFeed.archivedVersions.removeValue(forKey: record.post)
                }
                if let store = inbox {
                    try? await store.deleteMoments([record.post])
                }
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: "已向微信核对：该朋友圈已删除。", publishedPost: nil, deletedPostID: record.post, updatedFeed: probed.moments)
            }
            if let live = probed.post, live.remoteDeleted != true {
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: "已向微信核对：该朋友圈仍在服务端，未被删除（未自动重试）。", publishedPost: live, deletedPostID: nil, updatedFeed: probed.moments)
            }
            return .stillUncertain

        case "publish":
            if let expectedId = record.expectedPostId {
                if let existing = momentsFeed.snapshot?.posts.first(where: { $0.id == expectedId && $0.publisher == owner && $0.remoteDeleted != true }) {
                    try? ledger.finish(record.id, account: owner)
                    return .resolved(message: "已向微信核对：新朋友圈已发布成功。", publishedPost: existing, deletedPostID: nil, updatedFeed: nil)
                }
                if let probed = try? await probeMomentDetail(postId: expectedId),
                   account == owner, lease == currentLease,
                   let post = probed.post, !probed.deleted {
                    try? ledger.finish(record.id, account: owner)
                    return .resolved(message: "已向微信核对：新朋友圈已发布成功。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
                }
            }
            guard let (page, feed) = try? await loadUserMoments(username: owner, maxId: 0, md5: ""),
                  account == owner, lease == currentLease else { return .stillUncertain }
            let candidates = page.posts + (feed?.posts ?? [])
            if let matched = candidates.first(where: { record.matchesPublishedPost($0, ownAccount: owner) }) {
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: "已向微信核对：新朋友圈已发布成功。", publishedPost: matched, deletedPostID: nil, updatedFeed: feed)
            }
            if !page.unchanged && record.pageCoversSubmissionWindow(posts: page.posts, canLoadMore: page.canLoadMore) {
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: "已向微信核对：该朋友圈未发出，已解除锁定（未自动重发）。", publishedPost: nil, deletedPostID: nil, updatedFeed: feed)
            }
            return .stillUncertain

        case "like", "unlike", "comment", "delete_comment":
            guard let probed = try? await probeMomentDetail(postId: record.post),
                  account == owner, lease == currentLease else { return .stillUncertain }
            if probed.deleted {
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: "已向微信核对：目标动态已删除，已解除锁定。", publishedPost: nil, deletedPostID: nil, updatedFeed: probed.moments)
            }
            guard let post = probed.post else { return .stillUncertain }
            switch record.kind {
            case "like":
                guard let liked = post.liked else { return .stillUncertain }
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: liked ? "已向微信核对：点赞已生效。" : "已向微信核对：未点赞，已解除锁定。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
            case "unlike":
                guard let liked = post.liked else { return .stillUncertain }
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: !liked ? "已向微信核对：已取消点赞。" : "已向微信核对：仍为已赞状态，已解除锁定。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
            case "delete_comment":
                guard let cid = record.commentId else { return .stillUncertain }
                let stillThere = post.comments.contains { $0.id == cid }
                try? ledger.finish(record.id, account: owner)
                return .resolved(message: stillThere ? "已向微信核对：评论仍在服务端，已解除锁定。" : "已向微信核对：评论已删除。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
            case "comment":
                if let digest = record.contentDigest {
                    let matched = post.comments.contains {
                        $0.username == owner
                            && MomentsPending.contentDigest(for: $0.content) == digest
                            && abs(Double($0.createdAt) - record.createdAt.timeIntervalSince1970) <= 300
                    }
                    if matched {
                        try? ledger.finish(record.id, account: owner)
                        return .resolved(message: "已向微信核对：评论已发布。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
                    }
                }
                if Date().timeIntervalSince(record.createdAt) >= 15 {
                    try? ledger.finish(record.id, account: owner)
                    return .resolved(message: "已向微信核对：评论未发出，已解除锁定。", publishedPost: post, deletedPostID: nil, updatedFeed: probed.moments)
                }
                return .stillUncertain
            default:
                return .stillUncertain
            }

        default:
            return .stillUncertain
        }
    }
}

@MainActor
@Observable
final class MomentsFeedStore {
    var account = ""
    var snapshot: MomentsSnapshot?
    var archivedVersions: [String: String] = [:]
    var interactionsState = MomentsInteractionsState()
    var expandedMedia: Set<String> = []
    var draft = MomentDraft()
    var lastVisiblePostID: String?
    var lastSilentRefreshAt: Date?
    var restoredLease: UUID?
    var lastMomentsSyncError: String?

    func reset(for newAccount: String) {
        guard account != newAccount else { return }
        account = newAccount
        snapshot = nil
        archivedVersions = [:]
        interactionsState = newAccount.isEmpty ? MomentsInteractionsState() : MomentsInteractionsLedger(account: newAccount).read()
        expandedMedia = []
        draft = MomentDraft()
        lastVisiblePostID = nil
        lastSilentRefreshAt = nil
        restoredLease = nil
        lastMomentsSyncError = nil
    }

    func retainingHistory(_ feed: MomentsSnapshot, removing: Set<String> = []) -> MomentsSnapshot {
        var merged = Dictionary(uniqueKeysWithValues: (snapshot?.account == feed.account ? snapshot!.posts : [])
            .filter { !removing.contains($0.id) }
            .map { ($0.id, $0) })
        for post in feed.posts {
            if removing.contains(post.id) { continue }
            if post.publisher == feed.account && (post.remoteDeleted == true || post.deleteAccepted == true) {
                merged.removeValue(forKey: post.id)
                continue
            }
            merged[post.id] = post
        }
        let posts = merged.values
            .filter { !($0.publisher == feed.account && ($0.remoteDeleted == true || $0.deleteAccepted == true)) }
            .sorted { UInt64($0.id)! > UInt64($1.id)! }
        return .init(
            account: feed.account,
            posts: Array(posts.prefix(500)),
            canLoadMore: feed.canLoadMore,
            limited: feed.limited || posts.count > 500
        )
    }
}

@MainActor
private struct MomentCommentRow: View {
    let workspace: NativeWorkspace
    let post: MomentPost
    let commentIndex: UInt32
    let comment: MomentComment
    let displayText: String
    let canInteract: Bool
    let canDelete: Bool
    let onTapComment: () -> Void
    let onDelete: () -> Void
    let onOpenImage: (MomentCommentImage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Button(action: onTapComment) {
                    Text(verbatim: WeChatEmojiDisplay.bundled.render(displayText))
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(!canInteract || (comment.id ?? 0) == 0)
                Spacer(minLength: 8)
                if canDelete {
                    Button("删除", action: onDelete)
                        .font(.caption).buttonStyle(.borderless).tint(.red)
                        .disabled(!canInteract)
                }
            }
            if !comment.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(comment.images) { img in
                            MomentCommentImageTile(
                                workspace: workspace,
                                post: post,
                                commentIndex: commentIndex,
                                image: img
                            ) {
                                onOpenImage(img)
                            }
                        }
                    }
                }
            }
            if !comment.emojis.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(comment.emojis) { emoji in
                            MomentCommentEmojiTile(
                                workspace: workspace,
                                post: post,
                                commentIndex: commentIndex,
                                emoji: emoji
                            )
                        }
                    }
                }
            }
        }
    }
}

@MainActor
struct MomentsPanel: View {
    let workspace: NativeWorkspace
    @Environment(\.scenePhase) private var scene
    @State private var busy = false
    @State private var silentRefreshing = false
    @State private var reconcilingPending = false
    @State private var archiveNotice: String?
    @State private var notice: String?
    @State private var proposal: MomentProposal?
    @State private var pending: [MomentsPending] = []
    @State private var clearPending: MomentsPending?
    @State private var ledgerAvailable = true
    @State private var mediaViewer: MomentGallery?
    @State private var commentImageViewer: MomentCommentImageTarget?
    @State private var showingComposer = false
    @State private var sharedLink: ChatWebLink?
    @State private var inspectingMusicTarget: InspectingMusicTarget?
    @State private var confirmLocalDelete: MomentPost?
    @State private var showingInteractions = false
    @State private var jumpDetailPostID: String?
    @State private var highlightedPostID: String?
    @State private var commentMenuTarget: (post: MomentPost, comment: MomentComment)?
    @State private var showingCommentMenu = false
    @Environment(\.openURL) private var openURL
    private let ledger = MomentsSubmissionLedger.device

    private var feedStore: MomentsFeedStore { workspace.momentsFeed }
    private var snapshot: MomentsSnapshot? {
        get { feedStore.snapshot }
        nonmutating set { feedStore.snapshot = newValue }
    }
    private var archivedVersions: [String: String] {
        get { feedStore.archivedVersions }
        nonmutating set { feedStore.archivedVersions = newValue }
    }
    private var interactionsState: MomentsInteractionsState {
        get { feedStore.interactionsState }
        nonmutating set { feedStore.interactionsState = newValue }
    }
    private var expandedMedia: Set<String> {
        get { feedStore.expandedMedia }
        nonmutating set { feedStore.expandedMedia = newValue }
    }
    private var draft: MomentDraft {
        get { feedStore.draft }
        nonmutating set { feedStore.draft = newValue }
    }
    private var connected: Bool { workspace.phase == .connected && workspace.appInForeground && scene == .active }

    var body: some View {
        ScrollViewReader { scrollProxy in
            List {
                if !interactionsState.unreadIds.isEmpty {
                    Section {
                        Button {
                            showingInteractions = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "bell.badge.fill")
                                    .foregroundStyle(.orange)
                                Text("\(interactionsState.unreadIds.count) 条新互动消息 · 点击查看并跳转")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !pending.isEmpty {
                    Section("待核对操作") {
                        if reconcilingPending {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在向微信自动核对状态…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(pending) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(record.kind == "publish"
                                     ? "一条新朋友圈发布结果尚待向微信核对，不会自动重发。"
                                     : "动态 \(record.post) 的一次操作尚待向微信核对，不会自动重发。")
                                    .font(.caption).foregroundStyle(.orange)
                                HStack(spacing: 14) {
                                    Button("立即向微信核对状态") {
                                        Task { await reconcilePendingSubmissions(showNotice: true) }
                                    }
                                    .font(.caption)
                                    .disabled(busy || reconcilingPending || !connected)
                                    Button("仅解除锁定…") { clearPending = record }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .disabled(busy || reconcilingPending)
                                }
                            }
                        }
                    }
                }
                if let snapshot, snapshot.account == workspace.account {
                    ForEach(snapshot.posts) { post in
                        Section {
                            postRow(post)
                        }
                        .id(post.id)
                        .listRowBackground(highlightedPostID == post.id ? Color.accentColor.opacity(0.12) : nil)
                    }
                    Section {
                        if snapshot.limited { Text("已达本机显示上限，保留已读动态；可刷新重新读取。").font(.footnote).foregroundStyle(.secondary) }
                        if snapshot.canLoadMore {
                            Button("加载更多") { Task { await load("more") } }.disabled(busy || !connected)
                        } else if !snapshot.posts.isEmpty {
                            Text("本次未返回更多动态，或已达显示上限。可刷新重试。")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            ContentUnavailableView("暂未返回动态", systemImage: "photo.on.rectangle.angled",
                                                   description: Text("可下拉刷新；空结果不代表朋友圈为空。"))
                        }
                    }
                } else if !busy {
                    ContentUnavailableView("朋友圈", systemImage: "photo.on.rectangle.angled",
                                           description: Text("从当前授权账号读取朋友圈。"))
                }
                if busy { ProgressView("正在处理…") }
                if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
                if let archiveNotice { Text(archiveNotice).font(.footnote).foregroundStyle(.orange) }
                if !ledgerAvailable {
                    Text("操作记录不可用，已停用发送操作。请勿重复提交，先检查本机存储。")
                        .font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("朋友圈")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingInteractions = true
                    } label: {
                        Image(systemName: interactionsState.unreadIds.isEmpty ? "bell" : "bell.badge")
                    }
                    .accessibilityLabel("互动消息")
                    NavigationLink {
                        UserMomentsPanel(workspace: workspace, username: workspace.account, displayTitle: "我的朋友圈")
                    } label: {
                        Image(systemName: "person.crop.rectangle.stack")
                    }
                    .disabled(!connected).accessibilityLabel("我的朋友圈")
                    Button { showingComposer = true } label: { Image(systemName: "square.and.pencil") }
                        .disabled(!connected).accessibilityLabel("编辑朋友圈")
                    Button { Task { await load("refresh", force: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(busy || !connected).accessibilityLabel("刷新朋友圈")
                    Menu {
                        Button("核验已删除动态", systemImage: "checkmark.arrow.trianglehead.counterclockwise") {
                            Task { await verifyArchivedMoments() }
                        }
                        .disabled(busy || !connected || (snapshot?.posts.isEmpty ?? true))
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                }
            }
            .refreshable { await load("refresh", force: true) }
            .task(id: workspace.lease) {
                let owner = workspace.account
                if feedStore.account != owner {
                    feedStore.reset(for: owner)
                    showingComposer = false
                    showingInteractions = false
                    jumpDetailPostID = nil
                    highlightedPostID = nil
                    proposal = nil
                    clearPending = nil
                }
                reloadPending()
                if feedStore.snapshot == nil {
                    await restoreArchive(preserveDisplay: false)
                    await load("refresh", force: false, silent: false)
                } else {
                    if feedStore.restoredLease != workspace.lease {
                        await restoreArchive(preserveDisplay: true)
                    }
                    let shouldRefresh = feedStore.lastSilentRefreshAt.map { Date().timeIntervalSince($0) > 15 } ?? true
                    if connected && shouldRefresh {
                        await load("refresh", force: false, silent: true)
                    }
                }
                if connected && !pending.isEmpty {
                    await reconcilePendingSubmissions(showNotice: false)
                }
            }
            .sheet(isPresented: $showingInteractions) {
                MomentsInteractionsPanel(
                    workspace: workspace,
                    state: Binding(get: { feedStore.interactionsState }, set: { feedStore.interactionsState = $0 }),
                    onJump: { item in
                        showingInteractions = false
                        if snapshot?.posts.contains(where: { $0.id == item.postId }) == true {
                            highlightedPostID = item.postId
                            Task {
                                try? await Task.sleep(for: .milliseconds(150))
                                withAnimation {
                                    scrollProxy.scrollTo(item.postId, anchor: .top)
                                }
                                try? await Task.sleep(for: .seconds(2))
                                if highlightedPostID == item.postId {
                                    highlightedPostID = nil
                                }
                            }
                        } else {
                            jumpDetailPostID = item.postId
                        }
                    }
                )
            }
            .navigationDestination(item: $jumpDetailPostID) { postId in
                MomentDetailView(workspace: workspace, postId: postId)
            }
        }
        .sheet(item: $proposal) { item in
            MomentsActionSheet(proposal: item) { content in
                proposal = nil
                Task { await submit(item, content: content) }
            }
        }
        .confirmationDialog(
            commentMenuTarget.map { displayName(for: $0.comment.username, fallback: $0.comment.title) } ?? "评论操作",
            isPresented: $showingCommentMenu,
            titleVisibility: .visible
        ) {
            if let target = commentMenuTarget {
                if let id = target.comment.id, id != 0 {
                    Button("回复 \(displayName(for: target.comment.username, fallback: target.comment.title))") {
                        propose(target.post, kind: "comment", replyTo: target.comment)
                    }
                    if target.comment.username == workspace.account || target.post.publisher == workspace.account {
                        Button("删除评论", role: .destructive) {
                            propose(target.post, kind: "delete_comment", comment: target.comment)
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $mediaViewer) { item in MomentMediaViewer(workspace: workspace, gallery: item) }
        .sheet(item: $commentImageViewer) { item in MomentCommentImageViewer(workspace: workspace, target: item) }
        .confirmationDialog("从本机删除这条朋友圈记录？", isPresented: Binding(get: { confirmLocalDelete != nil }, set: { if !$0 { confirmLocalDelete = nil } }), titleVisibility: .visible) {
            Button("删除本机记录", role: .destructive) {
                guard let target = confirmLocalDelete else { return }
                confirmLocalDelete = nil
                Task { await deleteLocalMoment(target) }
            }
            Button("取消", role: .cancel) { confirmLocalDelete = nil }
        } message: {
            Text("仅移除本机保留的这条已删除朋友圈记录，不会向微信发送请求。")
        }
        .sheet(item: $commentImageViewer) { item in MomentCommentImageViewer(workspace: workspace, target: item) }
        .sheet(isPresented: $showingComposer) {
            MomentComposer(
                workspace: workspace,
                draft: Binding(get: { feedStore.draft }, set: { feedStore.draft = $0 }),
                ledger: ledger,
                ledgerAvailable: ledgerAvailable,
                hasPendingPublish: pending.contains { $0.kind == "publish" },
                onPublished: { feed, publishedPost in
                    let account = workspace.account
                    var base = feed.flatMap { $0.account == account && $0.valid ? $0 : nil }
                        ?? snapshot
                        ?? MomentsSnapshot(account: account, posts: [], canLoadMore: false, limited: false)
                    if let publishedPost, publishedPost.valid,
                       !base.posts.contains(where: { $0.id == publishedPost.id }) {
                        base = MomentsSnapshot(
                            account: base.account,
                            posts: [publishedPost] + base.posts,
                            canLoadMore: base.canLoadMore,
                            limited: base.limited
                        )
                    }
                    let retained = retainingHistory(base)
                    snapshot = retained
                    return await persist(retained, requiredPostIDs: publishedPost.map { [$0.id] } ?? [])
                },
                onPendingChanged: {
                    reloadPending()
                },
                onReconcilePending: {
                    await reconcilePendingSubmissions(showNotice: true)
                },
                onNotice: { message in
                    notice = message
                }
            ).id(workspace.lease)
        }
        .fullScreenCover(item: $sharedLink) { item in
            LinkOpenPanel(link: item, workspace: workspace, scene: .moments)
        }
        .sheet(item: $inspectingMusicTarget) { target in
            MusicCardRawInspectorPanel(
                card: target.card,
                rawXMLLoader: target.momentPostID.map { postID in
                    { await workspace.momentRawXML(postId: postID) }
                }
            )
        }
        .onChange(of: workspace.lease) { _, _ in mediaViewer = nil; sharedLink = nil; inspectingMusicTarget = nil; showingComposer = false }
        .onChange(of: scene) { _, value in if value != .active { mediaViewer = nil; sharedLink = nil; inspectingMusicTarget = nil } }
        .alert("已在微信确认此操作的结果？", isPresented: Binding(get: { clearPending != nil }, set: { if !$0 { clearPending = nil } })) {
            Button("已核对，只解除锁定", role: .destructive) {
                guard let record = clearPending else { return }
                do { try ledger.finish(record.id, account: workspace.account); reloadPending(); notice = "锁定已解除；不会重发之前的操作。" }
                catch { ledgerAvailable = false }
                clearPending = nil
            }
            Button("取消", role: .cancel) { clearPending = nil }
        } message: {
            Text("结果不明时不能自动重发。请先在官方微信检查，再确认。此按钮不会点赞、评论或删除。")
        }
        .confirmationDialog("从本机删除这条朋友圈记录？", isPresented: Binding(get: { confirmLocalDelete != nil }, set: { if !$0 { confirmLocalDelete = nil } }), titleVisibility: .visible) {
            Button("删除本机记录", role: .destructive) {
                guard let target = confirmLocalDelete else { return }
                confirmLocalDelete = nil
                Task { await deleteLocalMoment(target) }
            }
            Button("取消", role: .cancel) { confirmLocalDelete = nil }
        } message: {
            Text("仅移除本机保留的这条已删除朋友圈记录，不会向微信发送请求。")
        }
    }

    @ViewBuilder private func postRow(_ post: MomentPost) -> some View {
        let isRemoteDeleted = post.remoteDeleted == true
        HStack {
            NavigationLink {
                UserMomentsPanel(
                    workspace: workspace,
                    username: post.publisher,
                    displayTitle: post.publisher == workspace.account
                        ? "我的朋友圈"
                        : displayName(for: post.publisher, fallback: post.title)
                )
            } label: {
                HStack {
                    Avatar(chat: .init(id: post.publisher, title: post.title, symbol: "person.fill", tint: 0, group: false),
                           size: 40, store: workspace.messageInboxForDisplay, workspace: workspace)
                    VStack(alignment: .leading) {
                        Text(verbatim: displayName(for: post.publisher, fallback: post.title))
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if post.createdAt > 0 {
                            Text(verbatim: MomentDisplayPolicy.timestamp(post.createdAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if isRemoteDeleted {
                Button("删除", role: .destructive) { confirmLocalDelete = post }
                    .font(.caption).buttonStyle(.borderless)
                    .disabled(busy || !connected)
            } else if post.publisher == workspace.account {
                Button("删除", role: .destructive) { propose(post, kind: "delete_post") }
                    .font(.caption).buttonStyle(.borderless)
                    .disabled(busy || !connected || !ledgerAvailable || pending.contains { $0.post == post.id })
            }
        }
        if isRemoteDeleted {
            Label("该朋友圈已被删除，已保留原内容", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
        if !post.content.isEmpty { Text(verbatim: WeChatEmojiDisplay.bundled.render(post.content)).textSelection(.enabled) }
        if let share = post.share, share.kind != "channels" {
            MomentShareCardView(
                workspace: workspace,
                post: post,
                share: share,
                connected: connected,
                onOpenLink: { showArticle(post, share: share) },
                onInspectMusic: { inspectingMusicTarget = InspectingMusicTarget(card: $0, momentPostID: post.id) }
            )
        } else if post.mediaCount > 0 {
            if post.media.count == 1, let media = post.media.first {
                MomentMediaTile(workspace: workspace, post: post, media: media, presentation: .single) { openGallery(post, media: media, initial: $0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !post.media.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), alignment: .leading, spacing: 4) {
                    ForEach(Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia.contains(post.id))))) { media in
                        MomentMediaTile(workspace: workspace, post: post, media: media) { openGallery(post, media: media, initial: $0) }
                    }
                }
            } else {
                Label("\(post.mediaCount) 项媒体的元数据未匹配", systemImage: "photo.on.rectangle").font(.footnote).foregroundStyle(.secondary)
                if let issue = post.mediaIssue { Text(verbatim: issue).font(.caption2).textSelection(.enabled) }
            }
            if post.media.count > 9 {
                Button(expandedMedia.contains(post.id) ? "收起媒体" : "显示全部 \(post.media.count) 项媒体") {
                    if expandedMedia.contains(post.id) { expandedMedia.remove(post.id) }
                    else { expandedMedia.insert(post.id) }
                }.font(.footnote).buttonStyle(.borderless)
            }
            if let share = post.share { Text(verbatim: share.sourceLabel).font(.caption).foregroundStyle(.secondary) }
        }
        if let loc = post.location, !loc.displayLabel.isEmpty {
            Label(loc.displayLabel, systemImage: "mappin.and.ellipse")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        HStack {
            if let liked = post.liked {
                Button { propose(post, kind: liked ? "unlike" : "like") } label: {
                    Label(liked ? "取消点赞" : "点赞", systemImage: liked ? "heart.fill" : "heart")
                }.tint(post.liked == true ? .pink : .accentColor)
            } else { Text("点赞状态未知，请刷新").font(.caption).foregroundStyle(.secondary) }
            if let count = post.likeCount { Text("\(count)").foregroundStyle(.secondary) }
            Spacer()
            Button { propose(post, kind: "comment") } label: { Label("评论", systemImage: "text.bubble") }
        }
        .buttonStyle(.borderless)
        .disabled(busy || !connected || !ledgerAvailable || post.remoteDeleted == true || post.deleteAccepted == true || pending.contains { $0.post == post.id })
        if !post.likes.isEmpty {
            Text(post.likes.map { displayName(for: $0.username, fallback: $0.title) }.joined(separator: "、"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(Array(post.comments.enumerated()), id: \.offset) { idx, comment in
            let canInteract = !busy && connected && ledgerAvailable && post.remoteDeleted != true && post.deleteAccepted != true && !pending.contains { $0.post == post.id }
            let canDelete = (comment.username == workspace.account || post.publisher == workspace.account) && (comment.id ?? 0) != 0
            MomentCommentRow(
                workspace: workspace,
                post: post,
                commentIndex: UInt32(idx),
                comment: comment,
                displayText: commentDisplayText(comment),
                canInteract: canInteract,
                canDelete: canDelete,
                onTapComment: {
                    guard canInteract, (comment.id ?? 0) != 0 else { return }
                    if canDelete {
                        commentMenuTarget = (post, comment)
                        showingCommentMenu = true
                    } else {
                        propose(post, kind: "comment", replyTo: comment)
                    }
                },
                onDelete: {
                    propose(post, kind: "delete_comment", comment: comment)
                },
                onOpenImage: { img in
                    guard connected else { return }
                    commentImageViewer = .init(account: workspace.account, lease: workspace.lease, post: post, commentIndex: UInt32(idx), image: img)
                }
            )
        }
        if let record = pending.first(where: { $0.post == post.id }) {
            Text("此动态有一次结果尚待核对的操作。已锁定，避免重复提交。")
                .font(.caption).foregroundStyle(.orange)
            Text(record.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func displayName(for username: String, fallback: String) -> String {
        let name = fallback.isEmpty ? username : fallback
        return workspace.messageInboxForDisplay?.currentTitle(
            .init(id: username, title: name, symbol: "person.fill", tint: 0, group: false)
        ) ?? name
    }
    private func openGallery(_ post: MomentPost, media: MomentMedia, initial: MomentDownloaded) {
        guard connected else { return }
        let visible = Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia.contains(post.id))))
        guard visible.contains(where: { $0.index == media.index }) else { return }
        mediaViewer = .init(account: workspace.account, lease: workspace.lease, post: post, media: visible, selected: media.index, initial: initial)
    }
    private func showArticle(_ post: MomentPost, share: MomentShare) {
        guard connected, let destination = share.openableURL else { return }
        let card = LinkCard(kind: .link, title: share.title.isEmpty ? share.fallbackTitle : share.title,
                            summary: share.subtitle, url: destination.absoluteString, source: share.sourceLabel, durationSeconds: nil)
        sharedLink = .init(id: .init(threadID: "moments", serverOrLocalID: post.id), source: .card(card), address: destination)
    }
    private func commentDisplayText(_ comment: MomentComment) -> String {
        let author = displayName(for: comment.username, fallback: comment.title)
        if let replyUser = comment.replyUsername, !replyUser.isEmpty {
            let target = displayName(for: replyUser, fallback: replyUser)
            return "\(author) 回复 \(target)：\(comment.content)"
        }
        return "\(author)：\(comment.content)"
    }
    private func propose(_ post: MomentPost, kind: String, comment: MomentComment? = nil, replyTo: MomentComment? = nil) {
        guard connected, !busy, ledgerAvailable, post.remoteDeleted != true, post.deleteAccepted != true,
              snapshot?.account == workspace.account,
              snapshot?.posts.contains(where: { $0.id == post.id && $0.version == post.version }) == true,
              kind != "delete_post" || post.publisher == workspace.account else { return }
        proposal = .init(account: workspace.account, lease: workspace.lease, post: post,
                         authorTitle: displayName(for: post.publisher, fallback: post.title),
                         kind: kind, comment: comment, replyTo: replyTo,
                         replyAuthorTitle: replyTo.map { displayName(for: $0.username, fallback: $0.title) })
    }
    private func reloadPending() {
        do { pending = try ledger.read().filter { $0.account == workspace.account }; ledgerAvailable = true }
        catch { ledgerAvailable = false }
    }
    private func retainingHistory(_ feed: MomentsSnapshot, removing: Set<String> = []) -> MomentsSnapshot {
        feedStore.retainingHistory(feed, removing: removing)
    }
    private func restoreArchive(preserveDisplay: Bool = false) async {
        guard let store = workspace.messageInboxForDisplay else { return }
        let account = workspace.account, request = workspace.lease
        do {
            let rows = try await store.retainedMoments()
            var posts: [MomentPost] = [], cursor: String?
            var legacyOwnDeletedIDs: [String] = []
            for row in rows {
                let record = try JSONDecoder().decode(MomentArchiveRecord.self, from: row.value)
                guard record.valid, record.account == account,
                      row.key == (record.post?.id ?? "cursor") else { throw NativeIssue.invalidReply }
                if var post = record.post {
                    if record.schema < 3 {
                        post.remoteDeleted = false
                    }
                    if post.publisher == account && (post.deleteAccepted == true || post.remoteDeleted == true) {
                        legacyOwnDeletedIDs.append(post.id)
                    } else {
                        posts.append(post)
                    }
                } else {
                    cursor = record.sealed
                }
            }
            posts.sort { UInt64($0.id)! > UInt64($1.id)! }
            guard workspace.lease == request else { return }
            if !preserveDisplay || snapshot == nil {
                snapshot = .init(account: account, posts: posts, canLoadMore: false, limited: posts.count == 500)
            }
            if !legacyOwnDeletedIDs.isEmpty, let liveStore = workspace.inbox {
                try? await liveStore.deleteMoments(legacyOwnDeletedIDs)
            }
            guard connected else { return }
            let activeIDs = Set(posts.map(\.id))
            // Restore each native source only after authentication by the current
            // account's Keychain key. On failure keep display history, disable writes.
            var redecodedByID: [String: MomentPost] = [:]
            var needsArchiveUpgrade = false
            for row in rows where row.key != "cursor" && activeIDs.contains(row.key) {
                guard connected, workspace.lease == request else { return }
                let record = try JSONDecoder().decode(MomentArchiveRecord.self, from: row.value)
                if let redecoded = try await workspace.restoreMomentRecord(id: row.key, sealed: record.sealed) {
                    redecodedByID[redecoded.id] = redecoded
                }
                if let post = record.post, record.schema == 9 {
                    archivedVersions[post.id] = post.archiveVersion
                } else {
                    needsArchiveUpgrade = true
                }
            }
            if let cursor { _ = try await workspace.momentRecord(id: "cursor", restoring: cursor) }
            if !redecodedByID.isEmpty, workspace.lease == request {
                let basePosts = snapshot?.posts ?? posts
                let mergedPosts = basePosts.map { redecodedByID[$0.id] ?? $0 }
                let upgraded = MomentsSnapshot(
                    account: account,
                    posts: mergedPosts,
                    canLoadMore: snapshot?.canLoadMore ?? false,
                    limited: snapshot?.limited ?? (mergedPosts.count == 500)
                )
                snapshot = upgraded
                if needsArchiveUpgrade {
                    await persist(upgraded)
                }
            }
            feedStore.restoredLease = request
            archiveNotice = nil
        } catch {
            if workspace.lease == request { archiveNotice = "部分本机历史未能恢复；原记录保留，不会据此判定删除。" }
        }
    }
    @discardableResult
    private func persist(_ feed: MomentsSnapshot, requiredPostIDs: Set<String> = []) async -> Bool {
        guard let store = workspace.inbox, feed.account == workspace.account else { return false }
        let request = workspace.lease
        do {
            var changes: [(SQLiteInbox.LocalRecord, Int64)] = []
            var versions = archivedVersions
            var requiredFailed = false
            for post in feed.posts where versions[post.id] != post.archiveVersion {
                guard workspace.lease == request, connected else { return false }
                do {
                    guard let sealed = try await workspace.momentRecord(id: post.id) else {
                        if requiredPostIDs.contains(post.id) { requiredFailed = true }
                        continue
                    }
                    let record = MomentArchiveRecord(account: feed.account, post: post, sealed: sealed, schema: 9)
                    changes.append((try .init(key: post.id, record: record), Int64(post.createdAt)))
                    versions[post.id] = post.archiveVersion
                } catch {
                    if requiredPostIDs.contains(post.id) { requiredFailed = true }
                }
            }
            if let cursor = try? await workspace.momentRecord(id: "cursor"), workspace.lease == request {
                changes.append((try .init(key: "cursor", record: MomentArchiveRecord(account: feed.account, post: nil, sealed: cursor, schema: 3)), Int64.max))
            }
            if !changes.isEmpty {
                try await store.persistMoments(changes)
            }
            guard workspace.lease == request, feed.account == workspace.account else { return false }
            archivedVersions = versions
            archiveNotice = requiredFailed ? "部分新增内容未能全部保存，请检查存储空间；已有历史保留。" : nil
            return !requiredFailed
        } catch {
            if workspace.lease == request { archiveNotice = "本次新增内容未能全部保存，请检查存储空间；已有历史保留。" }
            return false
        }
    }
    private func load(_ mode: String, force: Bool = false, silent: Bool = false) async {
        guard connected else { return }
        if silent {
            guard !busy, !silentRefreshing else { return }
            silentRefreshing = true
        } else {
            guard !busy else { return }
            busy = true
        }
        defer {
            if silent { silentRefreshing = false } else { busy = false }
        }
        let owner = workspace.account
        do {
            let previousOwnIDs = Set((snapshot?.posts ?? []).filter { $0.publisher == owner }.map(\.id))
            let feed = try await workspace.loadMoments(mode: mode, force: force)
            guard connected, owner == workspace.account else { return }
            let retained = retainingHistory(feed)
            snapshot = retained
            if !silent { notice = nil }
            if mode == "refresh" { feedStore.lastSilentRefreshAt = .now }
            let currentIDs = Set(retained.posts.map(\.id))
            let vanishedOwnIDs = previousOwnIDs.subtracting(currentIDs)
            if !vanishedOwnIDs.isEmpty, let store = workspace.inbox {
                for id in vanishedOwnIDs { archivedVersions.removeValue(forKey: id) }
                try? await store.deleteMoments(Array(vanishedOwnIDs))
            }
            await persist(retained)
            workspace.reconcileMomentsFeedInteractions(retained.posts, notify: false)
            if mode == "refresh" {
                await syncInteractions()
                if force {
                    let freshIDs = Set(feed.posts.map(\.id))
                    let olderTargets = retained.posts.filter {
                        $0.remoteDeleted != true && $0.deleteAccepted != true && !freshIDs.contains($0.id)
                    }.prefix(15)
                    if !olderTargets.isEmpty {
                        await probeTargetsSilently(Array(olderTargets), owner: owner)
                    }
                }
            }
            if !pending.isEmpty {
                await reconcilePendingSubmissions(showNotice: false)
            }
        } catch {
            if !silent, connected, owner == workspace.account {
                notice = (error as? MomentsReadFailure)?.message ?? "读取失败，已有动态保留。请稍后刷新；若持续失败，请报告当时操作。"
            }
        }
    }
    private func probeTargetsSilently(_ targets: [MomentPost], owner: String) async {
        var latestFeed: MomentsSnapshot?
        let priorOwn = Set((snapshot?.posts ?? []).filter { $0.publisher == owner }.map(\.id))
        for item in targets {
            guard connected, owner == workspace.account, !Task.isCancelled else { break }
            if let probed = try? await workspace.probeMomentDetail(postId: item.id),
               let feed = probed.moments {
                latestFeed = feed
            }
        }
        guard connected, owner == workspace.account, let latestFeed else { return }
        let retained = retainingHistory(latestFeed)
        snapshot = retained
        let currentIDs = Set(retained.posts.map(\.id))
        let vanishedOwnIDs = priorOwn.subtracting(currentIDs)
        if !vanishedOwnIDs.isEmpty, let store = workspace.inbox {
            for id in vanishedOwnIDs { archivedVersions.removeValue(forKey: id) }
            try? await store.deleteMoments(Array(vanishedOwnIDs))
        }
        await persist(retained)
    }
    private func verifyArchivedMoments() async {
        guard !busy, connected, let currentPosts = snapshot?.posts else { return }
        let owner = workspace.account
        let targets = currentPosts.filter { $0.remoteDeleted != true && $0.deleteAccepted != true }.prefix(100)
        guard !targets.isEmpty else {
            notice = "当前没有需要核验的动态。"
            return
        }
        busy = true; defer { busy = false }
        var checked = 0
        var latestFeed: MomentsSnapshot?
        let priorDeleted = Set(currentPosts.filter { $0.remoteDeleted == true }.map(\.id))
        let priorOwn = Set(currentPosts.filter { $0.publisher == owner }.map(\.id))
        for item in targets {
            guard connected, owner == workspace.account, !Task.isCancelled else { break }
            checked += 1
            if let probed = try? await workspace.probeMomentDetail(postId: item.id),
               let feed = probed.moments {
                latestFeed = feed
            }
        }
        guard connected, owner == workspace.account else { return }
        if let latestFeed {
            let retained = retainingHistory(latestFeed)
            snapshot = retained
            let currentIDs = Set(retained.posts.map(\.id))
            let vanishedOwnIDs = priorOwn.subtracting(currentIDs)
            if !vanishedOwnIDs.isEmpty, let store = workspace.inbox {
                for id in vanishedOwnIDs { archivedVersions.removeValue(forKey: id) }
                try? await store.deleteMoments(Array(vanishedOwnIDs))
            }
            await persist(retained)
            let newlyDeleted = retained.posts.filter { $0.remoteDeleted == true && !priorDeleted.contains($0.id) }.count + vanishedOwnIDs.count
            notice = newlyDeleted > 0
                ? "已核验 \(checked) 条动态，发现并标记 \(newlyDeleted) 条已删除动态。"
                : "已核验 \(checked) 条动态，未发现新增已删除动态。"
        } else {
            notice = "已核验 \(checked) 条动态。"
        }
    }
    private func syncInteractions() async {
        guard connected else { return }
        await workspace.syncMomentsInteractionsInBackground(notify: false)
    }
    private func deleteLocalMoment(_ post: MomentPost) async {
        guard !busy, connected else { return }
        busy = true; defer { busy = false }
        let owner = workspace.account
        do {
            let feed = try await workspace.forgetMoment(id: post.id)
            guard connected, owner == workspace.account else { return }
            let retained = retainingHistory(feed, removing: [post.id])
            snapshot = retained
            archivedVersions.removeValue(forKey: post.id)
            if let store = workspace.inbox {
                try await store.deleteMoments([post.id])
            }
            notice = "已从本机删除该朋友圈记录。"
        } catch {
            if connected, owner == workspace.account {
                notice = "暂时无法从本机删除该记录，请重试。"
            }
        }
    }
    private func reconcilePendingSubmissions(showNotice: Bool = false) async {
        guard !reconcilingPending, connected, ledgerAvailable else { return }
        reloadPending()
        let records = pending
        guard !records.isEmpty else { return }
        let owner = workspace.account
        let currentLease = workspace.lease
        reconcilingPending = true
        defer { reconcilingPending = false }
        var resolvedMessages: [String] = []
        var latestFeed: MomentsSnapshot?
        var publishedPosts: [MomentPost] = []
        var deletedIDs: Set<String> = []
        for record in records {
            guard connected, workspace.account == owner, workspace.lease == currentLease, !Task.isCancelled else { break }
            switch await workspace.reconcilePendingMoment(record, ledger: ledger) {
            case .resolved(let message, let publishedPost, let deletedPostID, let updatedFeed):
                resolvedMessages.append(message)
                if let publishedPost { publishedPosts.append(publishedPost) }
                if let deletedPostID { deletedIDs.insert(deletedPostID) }
                if let updatedFeed { latestFeed = updatedFeed }
            case .stillUncertain:
                break
            }
        }
        guard workspace.account == owner, workspace.lease == currentLease else { return }
        if !deletedIDs.isEmpty || !publishedPosts.isEmpty || latestFeed != nil {
            var base = latestFeed.flatMap { $0.account == owner && $0.valid ? $0 : nil }
                ?? snapshot
                ?? MomentsSnapshot(account: owner, posts: [], canLoadMore: false, limited: false)
            for post in publishedPosts where post.valid && !deletedIDs.contains(post.id) {
                if !base.posts.contains(where: { $0.id == post.id }) {
                    base = MomentsSnapshot(
                        account: base.account,
                        posts: [post] + base.posts,
                        canLoadMore: base.canLoadMore,
                        limited: base.limited
                    )
                }
            }
            let retained = retainingHistory(base, removing: deletedIDs)
            snapshot = retained
            for id in deletedIDs { archivedVersions.removeValue(forKey: id) }
            await persist(retained)
        }
        reloadPending()
        if let lastMessage = resolvedMessages.last, (showNotice || !resolvedMessages.isEmpty) {
            notice = lastMessage
        } else if showNotice && !pending.isEmpty {
            notice = "暂未能确认操作状态，请稍后再试或保持联网。"
        }
    }

    private func submit(_ item: MomentProposal, content: String) async {
        guard !busy, connected, ledgerAvailable, snapshot?.account == workspace.account,
              item.account == workspace.account, item.lease == workspace.lease else { return }
        busy = true; defer { busy = false }
        let account = workspace.account
        let record = MomentsPending(
            id: UUID(),
            account: account,
            post: item.post.id,
            kind: item.kind,
            createdAt: .now,
            contentDigest: item.kind == "comment" ? MomentsPending.contentDigest(for: content) : nil,
            commentId: item.kind == "delete_comment" ? item.comment?.id : nil
        )
        do { try ledger.reserve(record); reloadPending() }
        catch { ledgerAvailable = false; notice = "无法保存操作记录，未提交。"; return }
        do {
            let reply = try await workspace.submitMoment(
                post: item.post,
                kind: item.kind,
                content: content,
                comment: item.comment?.id,
                replyCommentId: item.replyTo?.id,
                replyUsername: item.replyTo?.username,
                operation: record.id
            )
            guard let outcome = reply.momentsOutcome else { throw NativeIssue.invalidReply }
            if outcome.canFinishSubmission(kind: item.kind, archivePersisted: true) {
                try ledger.finish(record.id, account: account)
            }
            if account == workspace.account {
                reloadPending()
                if item.kind == "delete_post" && outcome.status == "accepted" {
                    let removedSet: Set<String> = [item.post.id]
                    let updated = reply.moments.flatMap { $0.account == account && $0.valid ? retainingHistory($0, removing: removedSet) : nil }
                        ?? snapshot.map { .init(account: account, posts: $0.posts.filter { $0.id != item.post.id }, canLoadMore: $0.canLoadMore, limited: $0.limited) }
                    if let updated { snapshot = updated }
                    archivedVersions.removeValue(forKey: item.post.id)
                    if let store = workspace.inbox {
                        try? await store.deleteMoments([item.post.id])
                    }
                    if let updated {
                        _ = await persist(updated)
                    }
                    guard account == workspace.account, item.lease == workspace.lease else { return }
                    notice = "动态已删除。"
                    return
                }
                if let feed = reply.moments, feed.account == account, feed.valid {
                    let removing: Set<String> = outcome.reason == "own_post_deleted" ? [item.post.id] : []
                    let retained = retainingHistory(feed, removing: removing)
                    snapshot = retained
                    if outcome.reason == "own_post_deleted", let store = workspace.inbox {
                        archivedVersions.removeValue(forKey: item.post.id)
                        try? await store.deleteMoments([item.post.id])
                    }
                    _ = await persist(retained)
                }
                guard account == workspace.account, item.lease == workspace.lease else { return }
                switch outcome.status {
                case "accepted":
                    notice = "微信已返回成功；已更新当前动态。"
                case "accepted_sync_pending", "needs_review":
                    await reconcilePendingSubmissions(showNotice: true)
                case "not_submitted":
                    switch outcome.reason {
                    case "post_deleted":
                        notice = "该朋友圈已被删除，已保留原内容并禁止操作。"
                    case "own_post_deleted":
                        notice = "该本人动态已被删除，已从本机移除。"
                    default:
                        notice = "未提交：\(outcome.reason)。请刷新后检查目标。"
                    }
                case "rejected": notice = "服务端拒绝本次操作；请刷新后检查，不会自动重发。"
                default:
                    await reconcilePendingSubmissions(showNotice: true)
                }
            }
        } catch {
            if account == workspace.account {
                await reconcilePendingSubmissions(showNotice: true)
                if pending.contains(where: { $0.id == record.id }) {
                    notice = "连接或结果读取失败，暂未能向微信核对；已锁定该动态，不会自动重发。"
                }
            }
        }
    }
}

private struct MomentProposal: Identifiable {
    let id = UUID()
    let account: String
    let lease: UUID
    let post: MomentPost
    let authorTitle: String
    let kind: String
    let comment: MomentComment?
    let replyTo: MomentComment?
    let replyAuthorTitle: String?
    var title: String {
        switch kind {
        case "like": "点赞"
        case "unlike": "取消点赞"
        case "delete_comment": "删除评论"
        case "delete_post": "删除本人动态"
        default: replyTo == nil ? "发表评论" : "回复评论"
        }
    }
    var destructive: Bool { kind == "delete_post" || kind == "delete_comment" }
}
private struct MomentsActionSheet: View {
    let proposal: MomentProposal
    let submit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var confirm = false
    var body: some View {
        NavigationStack {
            Form {
                Section("目标动态") { Text(verbatim: proposal.authorTitle).font(.headline); Text(verbatim: proposal.post.content).lineLimit(5) }
                if proposal.kind == "comment" {
                    if let replyTitle = proposal.replyAuthorTitle, let replyTo = proposal.replyTo {
                        Section("回复 \(replyTitle)") {
                            Text(verbatim: replyTo.content)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    Section(proposal.replyTo == nil ? "普通评论" : "回复内容") {
                        TextEditor(text: $text).frame(minHeight: 120)
                        Text("\(text.utf8.count)/2000 字节").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let comment = proposal.comment { Section("确认删除这条评论") { Text(verbatim: comment.content) } }
                Button("确认\(proposal.title)…", role: proposal.destructive ? .destructive : nil) { confirm = true }
                    .disabled(proposal.kind == "comment" && (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > 2000))
            }
            .navigationTitle(proposal.title)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .confirmationDialog("只提交一次\(proposal.title)？", isPresented: $confirm, titleVisibility: .visible) {
                Button("提交一次", role: proposal.destructive ? .destructive : nil) { submit(text) }
                Button("取消", role: .cancel) {}
            } message: { Text(proposal.kind == "delete_post" ? "删除这条本人动态？服务端接受后将从本机列表中移除；结果不明时不会重发。" : "确认提交此次操作？结果不明时不会重发。") }
        }
    }
}

@MainActor
struct UserMomentsPanel: View {
    let workspace: NativeWorkspace
    let username: String
    let displayTitle: String
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var posts: [MomentPost] = []
    @State private var nextMaxId: UInt64 = 0
    @State private var md5 = ""
    @State private var canLoadMore = false
    @State private var retTips: String?
    @State private var busy = false
    @State private var silentRefreshing = false
    @State private var loadedUsername = ""
    @State private var loadedAccount = ""
    @State private var notice: String?
    @State private var proposal: MomentProposal?
    @State private var pending: [MomentsPending] = []
    @State private var ledgerAvailable = true
    @State private var mediaViewer: MomentGallery?
    @State private var commentImageViewer: MomentCommentImageTarget?
    @State private var expandedMedia: Set<String> = []
    @State private var sharedLink: ChatWebLink?
    @State private var inspectingMusicTarget: InspectingMusicTarget?
    @State private var confirmLocalDelete: MomentPost?
    @State private var commentMenuTarget: (post: MomentPost, comment: MomentComment)?
    @State private var showingCommentMenu = false
    private let ledger = MomentsSubmissionLedger.device

    private var connected: Bool { workspace.phase == .connected && workspace.appInForeground && scene == .active }

    var body: some View {
        List {
            if let retTips, !retTips.isEmpty {
                Section {
                    Label(retTips, systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if !posts.isEmpty {
                ForEach(posts) { post in
                    Section {
                        postRow(post)
                    }
                }
                Section {
                    if canLoadMore {
                        Button("加载更多") { Task { await loadPage(more: true) } }
                            .disabled(busy || !connected)
                    } else {
                        Text("已显示当前可读取的全部动态。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if !busy {
                ContentUnavailableView(
                    "暂无朋友圈动态",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text(retTips ?? "对方可能未公开动态或暂未发布内容，可下拉刷新。")
                )
            }
            if busy { ProgressView("正在读取…") }
            if let notice { Text(notice).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .navigationTitle(displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { Task { await verifyUserPosts(silent: false) } } label: { Image(systemName: "checkmark.arrow.trianglehead.counterclockwise") }
                    .disabled(busy || !connected || posts.isEmpty)
                    .accessibilityLabel("核验动态状态")
                Button { Task { await loadPage(more: false) } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(busy || !connected)
                    .accessibilityLabel("刷新")
            }
        }
        .refreshable { await loadPage(more: false) }
        .task(id: "\(workspace.lease)-\(username)") {
            reloadPending()
            if loadedUsername != username || loadedAccount != workspace.account || posts.isEmpty {
                posts = []
                nextMaxId = 0
                md5 = ""
                canLoadMore = false
                retTips = nil
                loadedUsername = username
                loadedAccount = workspace.account
                await loadPage(more: false)
            } else if connected {
                await loadPage(more: false, silent: true)
            }
        }
        .sheet(item: $proposal) { item in
            MomentsActionSheet(proposal: item) { content in
                proposal = nil
                Task { await submit(item, content: content) }
            }
        }
        .confirmationDialog(
            commentMenuTarget.map { displayName(for: $0.comment.username, fallback: $0.comment.title) } ?? "评论操作",
            isPresented: $showingCommentMenu,
            titleVisibility: .visible
        ) {
            if let target = commentMenuTarget {
                if let id = target.comment.id, id != 0 {
                    Button("回复 \(displayName(for: target.comment.username, fallback: target.comment.title))") {
                        propose(target.post, kind: "comment", replyTo: target.comment)
                    }
                    if target.comment.username == workspace.account || target.post.publisher == workspace.account {
                        Button("删除评论", role: .destructive) {
                            propose(target.post, kind: "delete_comment", comment: target.comment)
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $mediaViewer) { item in MomentMediaViewer(workspace: workspace, gallery: item) }
        .sheet(item: $commentImageViewer) { item in MomentCommentImageViewer(workspace: workspace, target: item) }
        .confirmationDialog("从本机删除这条朋友圈记录？", isPresented: Binding(get: { confirmLocalDelete != nil }, set: { if !$0 { confirmLocalDelete = nil } }), titleVisibility: .visible) {
            Button("删除本机记录", role: .destructive) {
                guard let target = confirmLocalDelete else { return }
                confirmLocalDelete = nil
                Task { await deleteLocalMoment(target) }
            }
            Button("取消", role: .cancel) { confirmLocalDelete = nil }
        } message: {
            Text("仅移除本机保留的这条已删除朋友圈记录，不会向微信发送请求。")
        }
        .fullScreenCover(item: $sharedLink) { item in
            LinkOpenPanel(link: item, workspace: workspace, scene: .moments)
        }
        .sheet(item: $inspectingMusicTarget) { target in
            MusicCardRawInspectorPanel(
                card: target.card,
                rawXMLLoader: target.momentPostID.map { postID in
                    { await workspace.momentRawXML(postId: postID) }
                }
            )
        }
    }

    @ViewBuilder private func postRow(_ post: MomentPost) -> some View {
        let isRemoteDeleted = post.remoteDeleted == true
        HStack {
            Avatar(chat: .init(id: post.publisher, title: post.title, symbol: "person.fill", tint: 0, group: false),
                   size: 36, store: workspace.messageInboxForDisplay, workspace: workspace)
            VStack(alignment: .leading) {
                Text(verbatim: displayName(for: post.publisher, fallback: post.title)).font(.headline)
                if post.createdAt > 0 {
                    Text(verbatim: MomentDisplayPolicy.timestamp(post.createdAt)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isRemoteDeleted {
                Button("删除", role: .destructive) { confirmLocalDelete = post }
                    .font(.caption).buttonStyle(.borderless)
                    .disabled(busy || !connected)
            } else if post.publisher == workspace.account {
                Button("删除", role: .destructive) { propose(post, kind: "delete_post") }
                    .font(.caption).buttonStyle(.borderless)
                    .disabled(busy || !connected || !ledgerAvailable || pending.contains { $0.post == post.id })
            }
        }
        if isRemoteDeleted {
            Label("该朋友圈已被删除，已保留原内容", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        }
        if !post.content.isEmpty { Text(verbatim: WeChatEmojiDisplay.bundled.render(post.content)).textSelection(.enabled) }
        if let share = post.share, share.kind != "channels" {
            MomentShareCardView(
                workspace: workspace,
                post: post,
                share: share,
                connected: connected,
                onOpenLink: { showArticle(post, share: share) },
                onInspectMusic: { inspectingMusicTarget = InspectingMusicTarget(card: $0, momentPostID: post.id) }
            )
        } else if post.mediaCount > 0 {
            if post.media.count == 1, let media = post.media.first {
                MomentMediaTile(workspace: workspace, post: post, media: media, presentation: .single) { openGallery(post, media: media, initial: $0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if !post.media.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), alignment: .leading, spacing: 4) {
                    ForEach(Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia.contains(post.id))))) { media in
                        MomentMediaTile(workspace: workspace, post: post, media: media) { openGallery(post, media: media, initial: $0) }
                    }
                }
            }
            if post.media.count > 9 {
                Button(expandedMedia.contains(post.id) ? "收起媒体" : "显示全部 \(post.media.count) 项媒体") {
                    if expandedMedia.contains(post.id) { expandedMedia.remove(post.id) } else { expandedMedia.insert(post.id) }
                }.font(.footnote).buttonStyle(.borderless)
            }
            if let share = post.share { Text(verbatim: share.sourceLabel).font(.caption).foregroundStyle(.secondary) }
        }
        if let loc = post.location, !loc.displayLabel.isEmpty {
            Label(loc.displayLabel, systemImage: "mappin.and.ellipse")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        HStack {
            if let liked = post.liked {
                Button { propose(post, kind: liked ? "unlike" : "like") } label: {
                    Label(liked ? "取消点赞" : "点赞", systemImage: liked ? "heart.fill" : "heart")
                }.tint(post.liked == true ? .pink : .accentColor)
            } else { Text("点赞状态未知").font(.caption).foregroundStyle(.secondary) }
            if let count = post.likeCount { Text("\(count)").foregroundStyle(.secondary) }
            Spacer()
            Button { propose(post, kind: "comment") } label: { Label("评论", systemImage: "text.bubble") }
        }
        .buttonStyle(.borderless)
        .disabled(busy || !connected || !ledgerAvailable || isRemoteDeleted || post.deleteAccepted == true || pending.contains { $0.post == post.id })
        if !post.likes.isEmpty {
            Text(post.likes.map { displayName(for: $0.username, fallback: $0.title) }.joined(separator: "、"))
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(Array(post.comments.enumerated()), id: \.offset) { idx, comment in
            let canInteract = !busy && connected && ledgerAvailable && !isRemoteDeleted && post.deleteAccepted != true && !pending.contains { $0.post == post.id }
            let canDelete = (comment.username == workspace.account || post.publisher == workspace.account) && (comment.id ?? 0) != 0
            MomentCommentRow(
                workspace: workspace,
                post: post,
                commentIndex: UInt32(idx),
                comment: comment,
                displayText: commentDisplayText(comment),
                canInteract: canInteract,
                canDelete: canDelete,
                onTapComment: {
                    guard canInteract, (comment.id ?? 0) != 0 else { return }
                    if canDelete {
                        commentMenuTarget = (post, comment)
                        showingCommentMenu = true
                    } else {
                        propose(post, kind: "comment", replyTo: comment)
                    }
                },
                onDelete: {
                    propose(post, kind: "delete_comment", comment: comment)
                },
                onOpenImage: { img in
                    guard connected else { return }
                    commentImageViewer = .init(account: workspace.account, lease: workspace.lease, post: post, commentIndex: UInt32(idx), image: img)
                }
            )
        }
    }

    private func displayName(for user: String, fallback: String) -> String {
        let name = fallback.isEmpty ? user : fallback
        return workspace.messageInboxForDisplay?.currentTitle(
            .init(id: user, title: name, symbol: "person.fill", tint: 0, group: false)
        ) ?? name
    }

    private func reloadPending() {
        do { pending = try ledger.read().filter { $0.account == workspace.account }; ledgerAvailable = true }
        catch { ledgerAvailable = false }
    }

    private func openGallery(_ post: MomentPost, media: MomentMedia, initial: MomentDownloaded) {
        guard connected else { return }
        let visible = Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia.contains(post.id))))
        guard visible.contains(where: { $0.index == media.index }) else { return }
        mediaViewer = .init(account: workspace.account, lease: workspace.lease, post: post, media: visible, selected: media.index, initial: initial)
    }

    private func showArticle(_ post: MomentPost, share: MomentShare) {
        guard connected, let destination = share.openableURL else { return }
        let card = LinkCard(kind: .link, title: share.title.isEmpty ? share.fallbackTitle : share.title,
                            summary: share.subtitle, url: destination.absoluteString, source: share.sourceLabel, durationSeconds: nil)
        sharedLink = .init(id: .init(threadID: "moments", serverOrLocalID: post.id), source: .card(card), address: destination)
    }

    private func commentDisplayText(_ comment: MomentComment) -> String {
        let author = displayName(for: comment.username, fallback: comment.title)
        if let replyUser = comment.replyUsername, !replyUser.isEmpty {
            let target = displayName(for: replyUser, fallback: replyUser)
            return "\(author) 回复 \(target)：\(comment.content)"
        }
        return "\(author)：\(comment.content)"
    }

    private func propose(_ post: MomentPost, kind: String, comment: MomentComment? = nil, replyTo: MomentComment? = nil) {
        guard connected, !busy, ledgerAvailable, kind != "delete_post" || post.publisher == workspace.account else { return }
        proposal = .init(account: workspace.account, lease: workspace.lease, post: post,
                         authorTitle: displayName(for: post.publisher, fallback: post.title),
                         kind: kind, comment: comment, replyTo: replyTo,
                         replyAuthorTitle: replyTo.map { displayName(for: $0.username, fallback: $0.title) })
    }

    private func loadPage(more: Bool, silent: Bool = false) async {
        guard connected else { return }
        if silent {
            guard !busy, !silentRefreshing else { return }
            silentRefreshing = true
        } else {
            guard !busy else { return }
            busy = true
        }
        defer {
            if silent { silentRefreshing = false } else { busy = false }
        }
        let owner = workspace.account
        do {
            let reply = try await workspace.loadUserMoments(
                username: username,
                maxId: more ? nextMaxId : 0,
                md5: more ? "" : md5
            )
            let page = reply.page
            guard connected, owner == workspace.account else { return }
            if let tips = page.retTips, !tips.isEmpty { retTips = tips }
            if !page.md5.isEmpty { md5 = page.md5 }
            if !page.unchanged {
                var byId = Dictionary(uniqueKeysWithValues: (more ? posts : []).map { ($0.id, $0) })
                for post in page.posts { byId[post.id] = post }
                if !more, username != owner, let feedPosts = workspace.momentsFeed.snapshot?.posts {
                    for cached in feedPosts where cached.publisher == username && cached.remoteDeleted == true && byId[cached.id] == nil {
                        byId[cached.id] = cached
                    }
                }
                posts = byId.values.sorted { (UInt64($0.id) ?? 0) > (UInt64($1.id) ?? 0) }
            }
            if let updatedFeed = reply.moments, workspace.momentsFeed.account == owner {
                workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(updatedFeed)
            }
            if !page.unchanged {
                nextMaxId = UInt64(page.nextMaxId) ?? 0
                canLoadMore = page.canLoadMore
            }
            if !silent { notice = nil }
            if !more && !posts.isEmpty {
                await verifyUserPosts(silent: true)
            }
        } catch {
            if !silent, connected, owner == workspace.account {
                notice = (error as? MomentsReadFailure)?.message ?? "读取个人朋友圈失败，请稍后重试。"
            }
        }
    }

    private func verifyUserPosts(silent: Bool) async {
        guard connected else { return }
        if !silent {
            guard !busy else { return }
            busy = true
        }
        defer {
            if !silent { busy = false }
        }
        let owner = workspace.account
        let targets = posts.filter { $0.remoteDeleted != true && $0.deleteAccepted != true }.prefix(silent ? 10 : 50)
        var checked = 0
        var newlyDeleted = 0
        for item in targets {
            guard connected, owner == workspace.account, !Task.isCancelled else { break }
            checked += 1
            if let probed = try? await workspace.probeMomentDetail(postId: item.id) {
                if let feed = probed.moments, workspace.momentsFeed.account == owner {
                    workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(feed)
                }
                if probed.deleted {
                    if item.publisher == owner {
                        posts.removeAll { $0.id == item.id }
                        if let store = workspace.inbox {
                            try? await store.deleteMoments([item.id])
                        }
                    } else if let idx = posts.firstIndex(where: { $0.id == item.id }) {
                        if let updated = probed.post {
                            posts[idx] = updated
                        } else {
                            var copy = posts[idx]
                            copy.remoteDeleted = true
                            posts[idx] = copy
                        }
                    }
                    newlyDeleted += 1
                } else if let updated = probed.post,
                          let idx = posts.firstIndex(where: { $0.id == updated.id }) {
                    posts[idx] = updated
                }
            }
        }
        if !silent, connected, owner == workspace.account {
            notice = newlyDeleted > 0
                ? "已核验 \(checked) 条动态，发现并标记 \(newlyDeleted) 条已删除动态。"
                : "已核验 \(checked) 条动态，未发现新增已删除动态。"
        }
    }

    private func deleteLocalMoment(_ post: MomentPost) async {
        guard !busy, connected else { return }
        busy = true; defer { busy = false }
        let owner = workspace.account
        do {
            let feed = try await workspace.forgetMoment(id: post.id)
            guard connected, owner == workspace.account else { return }
            posts.removeAll { $0.id == post.id }
            if workspace.momentsFeed.account == owner {
                workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(feed, removing: [post.id])
                workspace.momentsFeed.archivedVersions.removeValue(forKey: post.id)
            }
            if let store = workspace.inbox {
                try await store.deleteMoments([post.id])
            }
            notice = "已从本机删除该朋友圈记录。"
        } catch {
            if connected, owner == workspace.account {
                notice = "暂时无法从本机删除该记录，请重试。"
            }
        }
    }

    private func submit(_ item: MomentProposal, content: String) async {
        guard !busy, connected, ledgerAvailable, item.account == workspace.account, item.lease == workspace.lease else { return }
        busy = true; defer { busy = false }
        let account = workspace.account
        let record = MomentsPending(
            id: UUID(),
            account: account,
            post: item.post.id,
            kind: item.kind,
            createdAt: .now,
            contentDigest: item.kind == "comment" ? MomentsPending.contentDigest(for: content) : nil,
            commentId: item.kind == "delete_comment" ? item.comment?.id : nil
        )
        do { try ledger.reserve(record); reloadPending() }
        catch { ledgerAvailable = false; notice = "无法保存操作记录，未提交。"; return }
        do {
            let reply = try await workspace.submitMoment(
                post: item.post,
                kind: item.kind,
                content: content,
                comment: item.comment?.id,
                replyCommentId: item.replyTo?.id,
                replyUsername: item.replyTo?.username,
                operation: record.id
            )
            guard let outcome = reply.momentsOutcome else { throw NativeIssue.invalidReply }
            if outcome.canFinishSubmission(kind: item.kind, archivePersisted: true) {
                try ledger.finish(record.id, account: account)
            }
            guard account == workspace.account, item.lease == workspace.lease else { return }
            reloadPending()
            if item.kind == "delete_post" && outcome.status == "accepted" {
                posts.removeAll { $0.id == item.post.id }
                if workspace.momentsFeed.account == account, let current = workspace.momentsFeed.snapshot {
                    workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(current, removing: [item.post.id])
                    workspace.momentsFeed.archivedVersions.removeValue(forKey: item.post.id)
                }
                if let store = workspace.inbox {
                    try? await store.deleteMoments([item.post.id])
                }
                notice = "动态已删除。"
            } else if outcome.status == "accepted_sync_pending" || outcome.status == "needs_review" {
                if case .resolved(let message, let updatedPost, let deletedID, _) = await workspace.reconcilePendingMoment(record, ledger: ledger) {
                    reloadPending()
                    if let deletedID { posts.removeAll { $0.id == deletedID } }
                    else if let updatedPost, let idx = posts.firstIndex(where: { $0.id == updatedPost.id }) { posts[idx] = updatedPost }
                    notice = message
                } else {
                    notice = "暂未能向微信确认状态；已锁定该动态，不会自动重发。"
                }
            } else if let updatedPost = reply.momentPost {
                if let idx = posts.firstIndex(where: { $0.id == updatedPost.id }) {
                    posts[idx] = updatedPost
                }
                notice = outcome.status == "accepted" ? "已更新当前动态。" : "操作已提交。"
            } else {
                notice = outcome.status == "accepted" ? "操作已成功。" : "未提交：\(outcome.reason)"
            }
        } catch {
            if account == workspace.account {
                if case .resolved(let message, let updatedPost, let deletedID, _) = await workspace.reconcilePendingMoment(record, ledger: ledger) {
                    reloadPending()
                    if let deletedID { posts.removeAll { $0.id == deletedID } }
                    else if let updatedPost, let idx = posts.firstIndex(where: { $0.id == updatedPost.id }) { posts[idx] = updatedPost }
                    notice = message
                } else {
                    reloadPending()
                    notice = "操作失败，暂未能向微信核对状态；不会自动重发。"
                }
            }
        }
    }
}

@MainActor
private struct MomentsInteractionsPanel: View {
    let workspace: NativeWorkspace
    @Binding var state: MomentsInteractionsState
    let onJump: (MomentInteraction) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let err = workspace.momentsFeed.lastMomentsSyncError, !err.isEmpty {
                    Section {
                        Text(verbatim: "同步提示：\(err)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                if state.interactions.isEmpty {
                    ContentUnavailableView(
                        "暂无互动消息",
                        systemImage: "bell",
                        description: Text("好友点赞、评论或回复你的朋友圈时，会同步显示在这里。")
                    )
                } else {
                    ForEach(state.interactions) { item in
                        Button {
                            var updated = state
                            updated.unreadIds.remove(item.id)
                            state = updated
                            MomentsInteractionsLedger(account: workspace.account).write(updated)
                            onJump(item)
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Avatar(
                                    chat: .init(id: item.fromUsername, title: item.fallbackAuthor, symbol: "person.fill", tint: 0, group: false),
                                    size: 38,
                                    store: workspace.messageInboxForDisplay,
                                    workspace: workspace
                                )
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(verbatim: displayName(for: item.fromUsername, fallback: item.fallbackAuthor))
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if state.unreadIds.contains(item.id) {
                                            Circle()
                                                .fill(Color.accentColor)
                                                .frame(width: 8, height: 8)
                                        }
                                        if item.createdAt > 0 {
                                            Text(verbatim: MomentDisplayPolicy.timestamp(item.createdAt))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(verbatim: WeChatEmojiDisplay.bundled.render(item.kind == 2 ? "\(item.actionSummary)\(item.content)" : item.actionSummary))
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                    if let ref = item.refContent, !ref.isEmpty {
                                        Text(verbatim: WeChatEmojiDisplay.bundled.render("原内容：\(ref)"))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("互动消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await workspace.syncMomentsInteractionsInBackground(notify: false) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    if !state.unreadIds.isEmpty {
                        Button("全部已读") {
                            var updated = state
                            updated.unreadIds.removeAll()
                            state = updated
                            MomentsInteractionsLedger(account: workspace.account).write(updated)
                        }
                    }
                    if !state.interactions.isEmpty {
                        Button("清空", role: .destructive) {
                            var updated = state
                            updated.interactions = []
                            updated.unreadIds = []
                            state = updated
                            MomentsInteractionsLedger(account: workspace.account).write(updated)
                        }
                    }
                }
            }
        }
    }

    private func displayName(for username: String, fallback: String) -> String {
        let name = fallback.isEmpty ? username : fallback
        return workspace.messageInboxForDisplay?.currentTitle(
            .init(id: username, title: name, symbol: "person.fill", tint: 0, group: false)
        ) ?? name
    }
}

@MainActor
private struct MomentDetailView: View {
    let workspace: NativeWorkspace
    let postId: String
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var post: MomentPost?
    @State private var busy = false
    @State private var notice: String?
    @State private var proposal: MomentProposal?
    @State private var pending: [MomentsPending] = []
    @State private var ledgerAvailable = true
    @State private var mediaViewer: MomentGallery?
    @State private var commentImageViewer: MomentCommentImageTarget?
    @State private var expandedMedia = false
    @State private var sharedLink: ChatWebLink?
    @State private var inspectingMusicTarget: InspectingMusicTarget?
    @State private var confirmLocalDelete: MomentPost?
    @State private var commentMenuTarget: (post: MomentPost, comment: MomentComment)?
    @State private var showingCommentMenu = false
    private let ledger = MomentsSubmissionLedger.device

    private var connected: Bool { workspace.phase == .connected && workspace.appInForeground && scene == .active }

    var body: some View {
        List {
            if let post {
                Section {
                    HStack {
                        NavigationLink {
                            UserMomentsPanel(
                                workspace: workspace,
                                username: post.publisher,
                                displayTitle: post.publisher == workspace.account
                                    ? "我的朋友圈"
                                    : displayName(for: post.publisher, fallback: post.title)
                            )
                        } label: {
                            HStack {
                                Avatar(chat: .init(id: post.publisher, title: post.title, symbol: "person.fill", tint: 0, group: false),
                                       size: 40, store: workspace.messageInboxForDisplay, workspace: workspace)
                                VStack(alignment: .leading) {
                                    Text(verbatim: displayName(for: post.publisher, fallback: post.title))
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if post.createdAt > 0 {
                                        Text(verbatim: MomentDisplayPolicy.timestamp(post.createdAt))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        if post.remoteDeleted == true {
                            Button("删除", role: .destructive) { confirmLocalDelete = post }
                                .font(.caption).buttonStyle(.borderless)
                                .disabled(busy || !connected)
                        } else if post.publisher == workspace.account {
                            Button("删除", role: .destructive) { propose(post, kind: "delete_post") }
                                .font(.caption).buttonStyle(.borderless)
                                .disabled(busy || !connected || !ledgerAvailable || pending.contains { $0.post == post.id })
                        }
                    }
                    if post.remoteDeleted == true {
                        Label("该朋友圈已被删除，已保留原内容", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !post.content.isEmpty { Text(verbatim: WeChatEmojiDisplay.bundled.render(post.content)).textSelection(.enabled) }
                    if let share = post.share, share.kind != "channels" {
                        MomentShareCardView(
                            workspace: workspace,
                            post: post,
                            share: share,
                            connected: connected,
                            onOpenLink: { showArticle(post, share: share) },
                            onInspectMusic: { inspectingMusicTarget = InspectingMusicTarget(card: $0, momentPostID: post.id) }
                        )
                    } else if post.mediaCount > 0 {
                        if post.media.count == 1, let media = post.media.first {
                            MomentMediaTile(workspace: workspace, post: post, media: media, presentation: .single) { openGallery(post, media: media, initial: $0) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else if !post.media.isEmpty {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), alignment: .leading, spacing: 4) {
                                ForEach(Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia)))) { media in
                                    MomentMediaTile(workspace: workspace, post: post, media: media) { openGallery(post, media: media, initial: $0) }
                                }
                            }
                        }
                        if post.media.count > 9 {
                            Button(expandedMedia ? "收起媒体" : "显示全部 \(post.media.count) 项媒体") { expandedMedia.toggle() }
                                .font(.footnote).buttonStyle(.borderless)
                        }
                        if let share = post.share { Text(verbatim: share.sourceLabel).font(.caption).foregroundStyle(.secondary) }
                    }
                    if let loc = post.location, !loc.displayLabel.isEmpty {
                        Label(loc.displayLabel, systemImage: "mappin.and.ellipse")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if let liked = post.liked {
                            Button { propose(post, kind: liked ? "unlike" : "like") } label: {
                                Label(liked ? "取消点赞" : "点赞", systemImage: liked ? "heart.fill" : "heart")
                            }.tint(post.liked == true ? .pink : .accentColor)
                        } else { Text("点赞状态未知").font(.caption).foregroundStyle(.secondary) }
                        if let count = post.likeCount { Text("\(count)").foregroundStyle(.secondary) }
                        Spacer()
                        Button { propose(post, kind: "comment") } label: { Label("评论", systemImage: "text.bubble") }
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy || !connected || !ledgerAvailable || post.remoteDeleted == true || pending.contains { $0.post == post.id })
                    if !post.likes.isEmpty {
                        Text(post.likes.map { displayName(for: $0.username, fallback: $0.title) }.joined(separator: "、"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(Array(post.comments.enumerated()), id: \.offset) { idx, comment in
                        let canInteract = !busy && connected && ledgerAvailable && post.remoteDeleted != true && !pending.contains { $0.post == post.id }
                        let canDelete = (comment.username == workspace.account || post.publisher == workspace.account) && (comment.id ?? 0) != 0
                        MomentCommentRow(
                            workspace: workspace,
                            post: post,
                            commentIndex: UInt32(idx),
                            comment: comment,
                            displayText: commentDisplayText(comment),
                            canInteract: canInteract,
                            canDelete: canDelete,
                            onTapComment: {
                                guard canInteract, (comment.id ?? 0) != 0 else { return }
                                if canDelete {
                                    commentMenuTarget = (post, comment)
                                    showingCommentMenu = true
                                } else {
                                    propose(post, kind: "comment", replyTo: comment)
                                }
                            },
                            onDelete: {
                                propose(post, kind: "delete_comment", comment: comment)
                            },
                            onOpenImage: { img in
                                guard connected else { return }
                                commentImageViewer = .init(account: workspace.account, lease: workspace.lease, post: post, commentIndex: UInt32(idx), image: img)
                            }
                        )
                    }
                }
            } else if !busy {
                ContentUnavailableView(
                    "无法加载该动态",
                    systemImage: "exclamationmark.triangle",
                    description: Text(notice ?? "该动态可能已被删除或暂不可见。")
                )
            }
            if busy { ProgressView("正在加载…") }
            if let notice, post != nil { Text(notice).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .navigationTitle("动态详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(busy || !connected)
            }
        }
        .task(id: "\(workspace.lease)-\(postId)") {
            reloadPending()
            await load()
        }
        .sheet(item: $proposal) { item in
            MomentsActionSheet(proposal: item) { content in
                proposal = nil
                Task { await submit(item, content: content) }
            }
        }
        .confirmationDialog(
            commentMenuTarget.map { displayName(for: $0.comment.username, fallback: $0.comment.title) } ?? "评论操作",
            isPresented: $showingCommentMenu,
            titleVisibility: .visible
        ) {
            if let target = commentMenuTarget {
                if let id = target.comment.id, id != 0 {
                    Button("回复 \(displayName(for: target.comment.username, fallback: target.comment.title))") {
                        propose(target.post, kind: "comment", replyTo: target.comment)
                    }
                    if target.comment.username == workspace.account || target.post.publisher == workspace.account {
                        Button("删除评论", role: .destructive) {
                            propose(target.post, kind: "delete_comment", comment: target.comment)
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $mediaViewer) { item in MomentMediaViewer(workspace: workspace, gallery: item) }
        .sheet(item: $commentImageViewer) { item in MomentCommentImageViewer(workspace: workspace, target: item) }
        .confirmationDialog("从本机删除这条朋友圈记录？", isPresented: Binding(get: { confirmLocalDelete != nil }, set: { if !$0 { confirmLocalDelete = nil } }), titleVisibility: .visible) {
            Button("删除本机记录", role: .destructive) {
                guard let target = confirmLocalDelete else { return }
                confirmLocalDelete = nil
                Task { await deleteLocalMoment(target) }
            }
            Button("取消", role: .cancel) { confirmLocalDelete = nil }
        } message: {
            Text("仅移除本机保留的这条已删除朋友圈记录，不会向微信发送请求。")
        }
        .fullScreenCover(item: $sharedLink) { item in
            LinkOpenPanel(link: item, workspace: workspace, scene: .moments)
        }
        .sheet(item: $inspectingMusicTarget) { target in
            MusicCardRawInspectorPanel(
                card: target.card,
                rawXMLLoader: target.momentPostID.map { postID in
                    { await workspace.momentRawXML(postId: postID) }
                }
            )
        }
    }

    private func displayName(for username: String, fallback: String) -> String {
        let name = fallback.isEmpty ? username : fallback
        return workspace.messageInboxForDisplay?.currentTitle(
            .init(id: username, title: name, symbol: "person.fill", tint: 0, group: false)
        ) ?? name
    }

    private func reloadPending() {
        do { pending = try ledger.read().filter { $0.account == workspace.account }; ledgerAvailable = true }
        catch { ledgerAvailable = false }
    }

    private func openGallery(_ post: MomentPost, media: MomentMedia, initial: MomentDownloaded) {
        guard connected else { return }
        let visible = Array(post.media.prefix(MomentDisplayPolicy.visibleCount(total: post.media.count, expanded: expandedMedia)))
        guard visible.contains(where: { $0.index == media.index }) else { return }
        mediaViewer = .init(account: workspace.account, lease: workspace.lease, post: post, media: visible, selected: media.index, initial: initial)
    }

    private func showArticle(_ post: MomentPost, share: MomentShare) {
        guard connected, let destination = share.openableURL else { return }
        let card = LinkCard(kind: .link, title: share.title.isEmpty ? share.fallbackTitle : share.title,
                            summary: share.subtitle, url: destination.absoluteString, source: share.sourceLabel, durationSeconds: nil)
        sharedLink = .init(id: .init(threadID: "moments", serverOrLocalID: post.id), source: .card(card), address: destination)
    }

    private func commentDisplayText(_ comment: MomentComment) -> String {
        let author = displayName(for: comment.username, fallback: comment.title)
        if let replyUser = comment.replyUsername, !replyUser.isEmpty {
            let target = displayName(for: replyUser, fallback: replyUser)
            return "\(author) 回复 \(target)：\(comment.content)"
        }
        return "\(author)：\(comment.content)"
    }

    private func propose(_ post: MomentPost, kind: String, comment: MomentComment? = nil, replyTo: MomentComment? = nil) {
        guard connected, !busy, ledgerAvailable, kind != "delete_post" || post.publisher == workspace.account else { return }
        proposal = .init(account: workspace.account, lease: workspace.lease, post: post,
                         authorTitle: displayName(for: post.publisher, fallback: post.title),
                         kind: kind, comment: comment, replyTo: replyTo,
                         replyAuthorTitle: replyTo.map { displayName(for: $0.username, fallback: $0.title) })
    }

    private func load() async {
        guard !busy, connected else { return }
        busy = true; defer { busy = false }
        let owner = workspace.account
        do {
            let probed = try await workspace.probeMomentDetail(postId: postId)
            if let feed = probed.moments, workspace.momentsFeed.account == owner {
                workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(feed)
            }
            if let loaded = probed.post {
                post = loaded
                notice = nil
            } else if probed.deleted,
                      var cached = workspace.momentsFeed.snapshot?.posts.first(where: { $0.id == postId }) {
                cached.remoteDeleted = true
                post = cached
                notice = nil
            } else {
                notice = "该动态可能已被删除或无法读取。"
            }
        } catch {
            notice = (error as? MomentsReadFailure)?.message ?? "该动态可能已被删除或无法读取。"
        }
    }

    private func deleteLocalMoment(_ post: MomentPost) async {
        guard !busy, connected else { return }
        busy = true; defer { busy = false }
        let owner = workspace.account
        do {
            let feed = try await workspace.forgetMoment(id: post.id)
            guard connected, owner == workspace.account else { return }
            if workspace.momentsFeed.account == owner {
                workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(feed, removing: [post.id])
                workspace.momentsFeed.archivedVersions.removeValue(forKey: post.id)
            }
            if let store = workspace.inbox {
                try await store.deleteMoments([post.id])
            }
            self.post = nil
            notice = "已从本机删除该朋友圈记录。"
        } catch {
            if connected, owner == workspace.account {
                notice = "暂时无法从本机删除该记录，请重试。"
            }
        }
    }

    private func submit(_ item: MomentProposal, content: String) async {
        guard !busy, connected, ledgerAvailable, item.account == workspace.account, item.lease == workspace.lease else { return }
        busy = true; defer { busy = false }
        let account = workspace.account
        let record = MomentsPending(
            id: UUID(),
            account: account,
            post: item.post.id,
            kind: item.kind,
            createdAt: .now,
            contentDigest: item.kind == "comment" ? MomentsPending.contentDigest(for: content) : nil,
            commentId: item.kind == "delete_comment" ? item.comment?.id : nil
        )
        do { try ledger.reserve(record); reloadPending() }
        catch { ledgerAvailable = false; notice = "无法保存操作记录，未提交。"; return }
        do {
            let reply = try await workspace.submitMoment(
                post: item.post,
                kind: item.kind,
                content: content,
                comment: item.comment?.id,
                replyCommentId: item.replyTo?.id,
                replyUsername: item.replyTo?.username,
                operation: record.id
            )
            guard let outcome = reply.momentsOutcome else { throw NativeIssue.invalidReply }
            if outcome.canFinishSubmission(kind: item.kind, archivePersisted: true) {
                try ledger.finish(record.id, account: account)
            }
            guard account == workspace.account, item.lease == workspace.lease else { return }
            reloadPending()
            if item.kind == "delete_post" && outcome.status == "accepted" {
                post = nil
                if workspace.momentsFeed.account == account, let current = workspace.momentsFeed.snapshot {
                    workspace.momentsFeed.snapshot = workspace.momentsFeed.retainingHistory(current, removing: [item.post.id])
                    workspace.momentsFeed.archivedVersions.removeValue(forKey: item.post.id)
                }
                if let store = workspace.inbox {
                    try? await store.deleteMoments([item.post.id])
                }
                notice = "动态已删除。"
            } else if outcome.status == "accepted_sync_pending" || outcome.status == "needs_review" {
                if case .resolved(let message, let updatedPost, let deletedID, _) = await workspace.reconcilePendingMoment(record, ledger: ledger) {
                    reloadPending()
                    if deletedID != nil { post = nil }
                    else if let updatedPost { post = updatedPost }
                    notice = message
                } else {
                    notice = "暂未能向微信确认状态；已锁定该动态，不会自动重发。"
                }
            } else if let updatedPost = reply.momentPost {
                post = updatedPost
                notice = outcome.status == "accepted" ? "已更新当前动态。" : "操作已提交。"
            } else {
                notice = outcome.status == "accepted" ? "操作已成功。" : "未提交：\(outcome.reason)"
            }
        } catch {
            if account == workspace.account {
                if case .resolved(let message, let updatedPost, let deletedID, _) = await workspace.reconcilePendingMoment(record, ledger: ledger) {
                    reloadPending()
                    if deletedID != nil { post = nil }
                    else if let updatedPost { post = updatedPost }
                    notice = message
                } else {
                    reloadPending()
                    notice = "操作失败，暂未能向微信核对状态；不会自动重发。"
                }
            }
        }
    }
}

@MainActor
private struct MomentShareCardView: View {
    let workspace: NativeWorkspace
    let post: MomentPost
    let share: MomentShare
    let connected: Bool
    let onOpenLink: () -> Void
    let onInspectMusic: (LinkCard) -> Void

    private var accentColor: Color {
        switch share.kind {
        case "channels_live": .pink
        case "channels_mega_video", "stream_video": .orange
        case "ting_listen", "ting_category": .indigo
        case "note": Color(red: 0.72, green: 0.52, blue: 0.24)
        case "chat_history": .blue
        case "finder_card", "finder_topic", "finder_shop": .orange
        case "mini_program", "lite_app": .purple
        case "sticker_pack": .mint
        case "coupon": .red
        case "game": .green
        default: .accentColor
        }
    }

    private var badgeText: String? {
        switch share.kind {
        case "channels_live": share.subtitle == "直播邀请" ? "直播邀请" : "视频号直播"
        case "channels_mega_video": "视频号长视频"
        case "stream_video": "视频分享"
        case "ting_listen": "听一听"
        case "ting_category": "听一听歌单"
        case "note": "微信笔记"
        case "chat_history": "聊天记录"
        case "finder_card": "视频号名片"
        case "finder_topic": "视频号话题"
        case "finder_shop": "视频号小店"
        case "mini_program": "小程序"
        case "lite_app": "轻应用"
        case "sticker_pack": "表情专辑"
        case "coupon": "卡券"
        case "game": "游戏"
        case "app_share": "应用分享"
        default: nil
        }
    }

    var body: some View {
        if share.isMusicStyle {
            let musicCard = share.asMusicLinkCard
            let cdnFallback: (() -> AnyView)? = post.media.first.map { cover in
                {
                    AnyView(
                        MomentMediaTile(
                            workspace: workspace,
                            post: post,
                            media: cover,
                            presentation: .cardCover,
                            coverOnly: true
                        ) { _ in }
                    )
                }
            }
            MusicCardView(
                card: musicCard,
                interactive: true,
                fallbackCover: cdnFallback,
                onOpenLink: (connected && share.openableURL != nil) ? onOpenLink : nil
            )
            .contextMenu {
                Button {
                    onInspectMusic(musicCard)
                } label: {
                    Label("查看原始内容", systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    ChatClipboard.copy(musicCard.music?.formattedRawContent(card: musicCard) ?? musicCard.headline)
                } label: {
                    Label("复制原始内容", systemImage: "doc.on.doc")
                }
                if let audio = share.playableAudioURL?.absoluteString {
                    Button {
                        ChatClipboard.copy(audio)
                    } label: {
                        Label("复制音频直链", systemImage: "waveform")
                    }
                }
                if let cover = share.coverImageURL?.absoluteString {
                    Button {
                        ChatClipboard.copy(cover)
                    } label: {
                        Label("复制封面链接", systemImage: "photo")
                    }
                }
                if let web = share.openableURL?.absoluteString {
                    Button {
                        ChatClipboard.copy(web)
                    } label: {
                        Label("复制网页链接", systemImage: "link")
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    onOpenLink()
                } label: {
                    HStack(spacing: 10) {
                        cardCoverView
                        VStack(alignment: .leading, spacing: 4) {
                            if let badgeText {
                                HStack(spacing: 4) {
                                    Image(systemName: share.symbolName)
                                        .font(.caption2.weight(.semibold))
                                    Text(badgeText)
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(accentColor)
                            }
                            Text(verbatim: WeChatEmojiDisplay.bundled.render(share.title.isEmpty ? share.fallbackTitle : share.title))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let subtitle = share.subtitle, !subtitle.isEmpty, subtitle != badgeText {
                                Text(verbatim: WeChatEmojiDisplay.bundled.render(subtitle))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if share.openableURL != nil {
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(!connected || share.openableURL == nil)
                .contextMenu {
                    if share.kind == "ting_listen" || share.kind == "ting_category" {
                        Button {
                            onInspectMusic(share.asMusicLinkCard)
                        } label: {
                            Label("查看原始内容", systemImage: "doc.text.magnifyingglass")
                        }
                    }
                    Button {
                        let summary = [share.title, share.subtitle, share.sourceLabel, share.openableURL?.absoluteString]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: "\n")
                        ChatClipboard.copy(summary)
                    } label: {
                        Label("复制卡片内容", systemImage: "doc.on.doc")
                    }
                    if let web = share.openableURL?.absoluteString {
                        Button {
                            ChatClipboard.copy(web)
                        } label: {
                            Label("复制链接", systemImage: "link")
                        }
                    }
                    if let cover = share.coverImageURL?.absoluteString {
                        Button {
                            ChatClipboard.copy(cover)
                        } label: {
                            Label("复制封面链接", systemImage: "photo")
                        }
                    }
                }
                Text(verbatim: share.sourceLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var cardCoverView: some View {
        let corner: CGFloat = share.kind == "finder_card" ? 28 : 8
        if let cover = post.media.first {
            ZStack {
                MomentMediaTile(
                    workspace: workspace,
                    post: post,
                    media: cover,
                    presentation: .cardCover,
                    coverOnly: true
                ) { _ in }
                if share.kind == "channels_mega_video" || share.kind == "stream_video" {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(radius: 2)
                }
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: corner))
        } else if let coverURL = share.coverImageURL {
            ZStack {
                MusicArtworkImage(
                    url: coverURL,
                    cornerRadius: corner,
                    size: 58,
                    fallbackSymbol: share.symbolName
                )
                if share.kind == "channels_mega_video" || share.kind == "stream_video" {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(radius: 2)
                }
            }
        } else {
            Image(systemName: share.symbolName)
                .font(.title3)
                .foregroundStyle(accentColor)
                .frame(width: 58, height: 58)
                .background(accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: corner))
        }
    }
}
