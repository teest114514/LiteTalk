import SwiftUI
import AVKit
import UIKit

struct MomentDownloaded: Identifiable {
    let id = UUID()
    let staging: AttachmentStaging
    let kind: String
    let byteCount: UInt64
}
private struct MomentMediaFailure: Error {
    let message: String
    let isTransient: Bool
    init(_ code: String?, diagnostic: MomentMediaDiagnostic? = nil) {
        if let diagnostic {
            message = diagnostic.label + (code == "media_tls_certificate" ? " · 证书校验失败" : "")
            isTransient = ["route", "dns", "connect"].contains(diagnostic.stage)
            return
        }
        isTransient = code == "busy"
        switch code {
        case "media_format": message = "媒体格式暂不支持"
        case "media_no_source", "invalid_page": message = "媒体信息已变化，请刷新"
        case "media_limit": message = "媒体超过显示上限"
        case "not_approved", "not_approved_address": message = "媒体地址未获准"
        case "busy": message = "[M-BUSY] 正在同步，请稍后重试"
        case "cancelled", "invalid_state": message = "[M-CANCELLED] 媒体读取已取消"
        default: message = "媒体下载失败，点此重试"
        }
    }
}

extension NativeWorkspace {
    func fetchMomentMedia(post: MomentPost, media: MomentMedia, preview: Bool) async throws -> MomentDownloaded {
        guard !Task.isCancelled, appInForeground, canAccessPairingData,
              messageInboxForDisplay != nil, post.valid else { throw NativeIssue.unavailable }
        let request = lease
        let staging = try AttachmentStaging(name: preview || media.mediaType != 6 ? "朋友圈图片.jpg" : "朋友圈视频.mp4",
                                            boundary: .atMost(32 * 1024 * 1024), readable: true)
        // A storage-only key, never a conversation/send target. Slot metadata is
        // hashed by the existing account cache; no source URL or key crosses FFI.
        let key = MessageKey(threadID: "moments", serverOrLocalID: post.id)
        let slot = AccountMediaCache.Slot(account: account, key: key,
            variant: (preview || media.mediaType != 6 ? "picture" : "video") + "-moments-\(media.index)-\(preview)",
            packet: Data((media.cacheKey ?? post.version).utf8))
        if let receipt = await AccountMediaCache.shared.restore(slot, to: staging, formats: ["moments-jpeg", "moments-mp4"]) {
            guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
            return .init(staging: staging, kind: receipt.format == "moments-mp4" ? "video" : "image", byteCount: receipt.bytes)
        }
        guard phase == .connected, let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let generation = receptionGeneration
        let tracked = trackDownload(.moments(post: post.id, index: media.index, preview: preview), staging: staging)
        var completed = false
        defer { finishDownload(tracked, completed: completed) }
        let signal = try FileTransferSignal()
        let monitor = Task {
            while !Task.isCancelled {
                guard self.lease == request, self.appInForeground, self.phase == .connected else { signal.cancel(); return }
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        let reply = try await owner.streamFile(["account":account, "generation":generation,
            "post":post.id, "version":post.version, "index":media.index, "preview":preview],
            into: staging, kind: .moments, signal: signal)
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled, appInForeground else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedFile" else { throw MomentMediaFailure(reply.error, diagnostic: reply.momentsMediaError) }
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled, appInForeground,
              reply.kind == "verifiedFile", let receipt = reply.verifiedFile, receipt.isValid,
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount),
              let kind = reply.momentsMediaKind, ["image", "video"].contains(kind) else { throw NativeIssue.invalidReply }
        if kind == "video" {
            let asset = PrivateClip.localAsset(staging.url)
            guard !preview, try await asset.load(.isPlayable),
                  try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw NativeIssue.invalidReply }
        } else {
            guard UIImage(contentsOfFile: staging.url.path) != nil else { throw NativeIssue.invalidReply }
        }
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        let format = kind == "video" ? "moments-mp4" : "moments-jpeg"
        await AccountMediaCache.shared.save(slot, staging: staging, url: staging.url, receipt: receipt, format: format)
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        // Default retained-history media use the existing kept root and storage
        // accounting. Explicitly clearing kept media in Settings remains allowed.
        try await AccountMediaCache.shared.setKept(true, original: .init(slot: slot, receipt: receipt, format: format),
                                                   staging: staging, url: staging.url)
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        completed = true
        return .init(staging: staging, kind: kind, byteCount: receipt.byteCount)
    }

    func fetchMomentCommentMedia(
        post: MomentPost,
        commentIndex: UInt32,
        index: UInt32,
        kind: String,
        cacheKey: String?,
        preview: Bool
    ) async throws -> MomentDownloaded {
        guard !Task.isCancelled, appInForeground, canAccessPairingData,
              messageInboxForDisplay != nil, post.valid else { throw NativeIssue.unavailable }
        let request = lease
        let staging = try AttachmentStaging(
            name: kind == "emoji" ? "评论表情.gif" : "评论图片.jpg",
            boundary: .atMost(12 * 1024 * 1024),
            readable: true
        )
        let key = MessageKey(threadID: "moments", serverOrLocalID: post.id)
        let slot = AccountMediaCache.Slot(
            account: account,
            key: key,
            variant: "comment-\(kind)-\(commentIndex)-\(index)-\(preview)",
            packet: Data((cacheKey ?? post.version).utf8)
        )
        if let receipt = await AccountMediaCache.shared.restore(slot, to: staging, formats: ["moments-jpeg", "moments-sticker"]) {
            guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
            let resolvedKind = receipt.format == "moments-sticker" ? "sticker" : "image"
            return .init(staging: staging, kind: resolvedKind, byteCount: receipt.bytes)
        }
        guard phase == .connected, let owner = link, receptionGeneration != 0 else { throw NativeIssue.unavailable }
        let generation = receptionGeneration
        let signal = try FileTransferSignal()
        let monitor = Task {
            while !Task.isCancelled {
                guard self.lease == request, self.appInForeground, self.phase == .connected else { signal.cancel(); return }
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            }
        }
        defer { monitor.cancel() }
        let reply = try await owner.streamFile(
            [
                "account": account,
                "generation": generation,
                "post": post.id,
                "version": post.version,
                "index": index,
                "preview": preview,
                "comment_index": commentIndex,
                "comment_kind": kind,
            ],
            into: staging,
            kind: .moments,
            signal: signal
        )
        guard acceptsRead(reply, owner: owner, request: request), !Task.isCancelled, appInForeground else { throw NativeIssue.unavailable }
        guard reply.kind == "verifiedFile" else { throw MomentMediaFailure(reply.error, diagnostic: reply.momentsMediaError) }
        guard let receipt = reply.verifiedFile, receipt.isValid,
              staging.ready(at: staging.url, confirmedBytes: receipt.byteCount),
              let mediaKind = reply.momentsMediaKind, ["image", "sticker"].contains(mediaKind) else {
            throw NativeIssue.invalidReply
        }
        if mediaKind == "image" {
            guard UIImage(contentsOfFile: staging.url.path) != nil else { throw NativeIssue.invalidReply }
        } else {
            guard let data = try? Data(contentsOf: staging.url), !data.isEmpty else { throw NativeIssue.invalidReply }
        }
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        let format = mediaKind == "sticker" ? "moments-sticker" : "moments-jpeg"
        await AccountMediaCache.shared.save(slot, staging: staging, url: staging.url, receipt: receipt, format: format)
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        try await AccountMediaCache.shared.setKept(
            true,
            original: .init(slot: slot, receipt: receipt, format: format),
            staging: staging,
            url: staging.url
        )
        guard lease == request, appInForeground, !Task.isCancelled else { throw NativeIssue.unavailable }
        return .init(staging: staging, kind: mediaKind, byteCount: receipt.byteCount)
    }
}

@MainActor
struct MomentMediaTile: View {
    let workspace: NativeWorkspace
    let post: MomentPost
    let media: MomentMedia
    var presentation: MomentMediaPresentation = .grid
    var coverOnly = false
    let open: (MomentDownloaded) -> Void
    @Environment(\.scenePhase) private var scene
    @State private var thumbnail: UIImage?
    @State private var loading = false
    @State private var opening = false
    @State private var issue: String?
    @State private var retry = 0
    private var active: Bool { scene == .active && workspace.appInForeground && workspace.messageInboxForDisplay != nil }
    private var taskKey: String { "\(workspace.lease)-\(post.id)-\(post.version)-\(media.index)-\(active)-\(retry)" }

    private var displayRatio: CGFloat {
        let fallback = thumbnail.map { Double($0.size.width / max(1, $0.size.height)) } ?? (media.mediaType == 6 ? 16.0 / 9.0 : 1)
        return CGFloat(MomentMediaLayout.ratio(width: media.width, height: media.height, fallback: fallback))
    }
    private var preview: some View {
        GeometryReader { proxy in
            ZStack {
                Color.secondary.opacity(0.08)
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable()
                        .aspectRatio(contentMode: presentation == .single ? .fit : .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else { Image(systemName: media.mediaType == 6 ? "play.rectangle" : "photo").font(.title2) }
                if loading || opening { ProgressView().padding(6).background(.regularMaterial, in: Capsule()) }
                if media.mediaType == 6, thumbnail != nil, !coverOnly {
                    Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white).shadow(radius: 2)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height).clipped().contentShape(Rectangle())
        }
        .aspectRatio(presentation == .single ? displayRatio : 1, contentMode: .fit)
        .frame(maxWidth: presentation == .single ? CGFloat(MomentMediaLayout.singleSize(availableWidth: 300, ratio: Double(displayRatio)).width) : .infinity, maxHeight: presentation == .single ? 360 : nil, alignment: .leading)
        .clipped()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if coverOnly { preview.accessibilityHidden(true) }
            else {
                Button { Task { await openMedia() } } label: { preview }
                    .buttonStyle(.plain)
                    .disabled(!active || opening || !media.originalAvailable)
                    .accessibilityLabel(media.mediaType == 6 ? "打开朋友圈视频" : "打开朋友圈图片")
            }
            if let issue, !coverOnly {
                Text(verbatim: issue).font(.caption2).textSelection(.enabled)
                Button(media.previewAvailable ? "重试预览" : "重试打开") {
                    if media.previewAvailable { retry += 1 } else { Task { await openMedia() } }
                }.font(.caption2).disabled(!active || loading || opening)
            } else if !coverOnly && !media.previewAvailable && !media.originalAvailable {
                Text(verbatim: media.sourceIssue).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .task(id: taskKey) {
            thumbnail = nil
            issue = nil
            guard active, media.previewAvailable else { return }
            loading = true
            defer { loading = false }
            for attempt in 0..<2 {
                do {
                    let file = try await workspace.fetchMomentMedia(post: post, media: media, preview: true)
                    guard active, !Task.isCancelled else { return }
                    thumbnail = UIImage(contentsOfFile: file.staging.url.path)
                    issue = nil
                    return
                } catch {
                    guard active, !Task.isCancelled else { return }
                    if attempt == 0, let failure = error as? MomentMediaFailure, failure.isTransient {
                        try? await Task.sleep(for: .milliseconds(350))
                        guard active, !Task.isCancelled else { return }
                        continue
                    }
                    issue = (error as? MomentMediaFailure)?.message ?? "预览失败，点此重试"
                }
            }
        }
        .onDisappear { thumbnail = nil }
    }

    private func openMedia() async {
        guard active, !opening else { return }
        opening = true
        defer { opening = false }
        do {
            let file = try await workspace.fetchMomentMedia(post: post, media: media, preview: false)
            guard active, !Task.isCancelled else { return }
            issue = nil
            open(file)
        } catch { if active { issue = (error as? MomentMediaFailure)?.message ?? "打开失败，可重试预览" } }
    }
}

struct MomentGallery: Identifiable {
    let id = UUID()
    let account: String
    let lease: UUID
    let post: MomentPost
    let media: [MomentMedia]
    let selected: UInt32
    let initial: MomentDownloaded
}

@MainActor
struct MomentMediaViewer: View {
    let workspace: NativeWorkspace
    let gallery: MomentGallery
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UInt32

    init(workspace: NativeWorkspace, gallery: MomentGallery) {
        self.workspace = workspace; self.gallery = gallery
        _selected = State(initialValue: gallery.selected)
    }
    private var position: Int { gallery.media.firstIndex(where: { $0.index == selected }) ?? 0 }
    var body: some View {
        NavigationStack {
            TabView(selection: $selected) {
                ForEach(gallery.media) { media in
                    MomentGalleryPage(workspace: workspace, account: gallery.account, lease: gallery.lease, post: gallery.post, media: media,
                        selected: selected == media.index,
                        initial: media.index == gallery.selected ? gallery.initial : nil)
                        .tag(media.index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: workspace.lease) { _, next in if next != gallery.lease { dismiss() } }
            .navigationTitle("\(position + 1) / \(gallery.media.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { selected = gallery.media[position - 1].index } label: { Image(systemName: "chevron.left") }
                        .disabled(position == 0).accessibilityLabel("上一项媒体")
                    Spacer()
                    Text("左右滑动查看").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { selected = gallery.media[position + 1].index } label: { Image(systemName: "chevron.right") }
                        .disabled(position + 1 >= gallery.media.count).accessibilityLabel("下一项媒体")
                }
            }
        }
    }
}

@MainActor
private struct MomentGalleryPage: View {
    let workspace: NativeWorkspace
    let account: String
    let lease: UUID
    let post: MomentPost
    let media: MomentMedia
    let selected: Bool
    let initial: MomentDownloaded?
    @State private var file: MomentDownloaded?
    @State private var player: AVPlayer?
    @State private var failure: String?
    @State private var retry = 0
    private var active: Bool { selected && workspace.account == account && workspace.lease == lease && workspace.appInForeground }
    private var taskKey: String { "\(workspace.lease)-\(active)-\(retry)" }
    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let file, active {
                    if file.kind == "video" { VideoPlayer(player: player) }
                    else if let image = UIImage(contentsOfFile: file.staging.url.path) {
                        ScrollView(.vertical) {
                            Image(uiImage: image).resizable().scaledToFit().containerRelativeFrame(.horizontal)
                        }
                    } else { ContentUnavailableView("媒体不可用", systemImage: "photo") }
                } else if let failure {
                    ContentUnavailableView {
                        Label("媒体暂不可用", systemImage: "exclamationmark.triangle")
                    } description: { Text(verbatim: failure) } actions: {
                        Button("重试当前项") { retry += 1 }.buttonStyle(.bordered)
                    }
                } else { ProgressView("正在读取当前媒体…") }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let file, active, let source = PhotosMediaSource(moment: file) {
                // A plain control avoids the former material rectangle/shadow.
                PhotosMediaSaveButton(source: source, flat: true, permits: {
                    active && file.staging.ready(at: file.staging.url, confirmedBytes: file.byteCount)
                }).id(file.id).padding(.vertical, 8)
            }
        }
        .task(id: taskKey) {
            player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
            file = nil; failure = nil
            guard active else { return } // TabView's adjacent pages must not download.
            do {
                let loaded: MomentDownloaded
                if let initial, initial.staging.ready(at: initial.staging.url, confirmedBytes: initial.byteCount) { loaded = initial }
                else { loaded = try await workspace.fetchMomentMedia(post: post, media: media, preview: false) }
                guard active, !Task.isCancelled else { return }
                file = loaded
                if loaded.kind == "video" {
                    player = AVPlayer(playerItem: AVPlayerItem(asset: PrivateClip.localAsset(loaded.staging.url)))
                }
            } catch {
                if active, !Task.isCancelled { failure = (error as? MomentMediaFailure)?.message ?? "读取失败，请重试当前项" }
            }
        }
        .onDisappear { player?.pause(); player?.replaceCurrentItem(with: nil); player = nil; file = nil }
    }
}

struct MomentCommentImageTarget: Identifiable {
    let id = UUID()
    let account: String
    let lease: UUID
    let post: MomentPost
    let commentIndex: UInt32
    let image: MomentCommentImage
}

@MainActor
struct MomentCommentImageTile: View {
    let workspace: NativeWorkspace
    let post: MomentPost
    let commentIndex: UInt32
    let image: MomentCommentImage
    let onOpen: () -> Void
    @Environment(\.scenePhase) private var scene
    @State private var thumbnail: UIImage?
    @State private var loading = false
    @State private var failed = false
    @State private var retry = 0
    private var active: Bool { scene == .active && workspace.appInForeground && workspace.messageInboxForDisplay != nil }
    private var taskKey: String { "\(workspace.lease)-\(post.id)-\(post.version)-\(commentIndex)-\(image.index)-\(active)-\(retry)" }

    var body: some View {
        Button {
            if failed && thumbnail == nil {
                retry += 1
            } else {
                onOpen()
            }
        } label: {
            ZStack {
                Color.secondary.opacity(0.08)
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else if failed {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if loading {
                    ProgressView().scaleEffect(0.75)
                }
            }
            .frame(width: 78, height: 78)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!active || (!image.previewAvailable && !image.originalAvailable))
        .accessibilityLabel("查看评论图片")
        .task(id: taskKey) {
            thumbnail = nil
            failed = false
            guard active, image.previewAvailable else { return }
            loading = true
            defer { loading = false }
            do {
                let downloaded = try await workspace.fetchMomentCommentMedia(
                    post: post,
                    commentIndex: commentIndex,
                    index: image.index,
                    kind: "image",
                    cacheKey: image.cacheKey,
                    preview: true
                )
                guard active, !Task.isCancelled else { return }
                thumbnail = UIImage(contentsOfFile: downloaded.staging.url.path)
            } catch {
                if active, !Task.isCancelled { failed = true }
            }
        }
    }
}

@MainActor
struct MomentCommentImageViewer: View {
    let workspace: NativeWorkspace
    let target: MomentCommentImageTarget
    @Environment(\.dismiss) private var dismiss
    @State private var file: MomentDownloaded?
    @State private var failure: String?
    @State private var retry = 0
    private var active: Bool { workspace.account == target.account && workspace.lease == target.lease && workspace.appInForeground }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Group {
                    if let file, active, let uiImage = UIImage(contentsOfFile: file.staging.url.path) {
                        ScrollView(.vertical) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFit()
                                .containerRelativeFrame(.horizontal)
                        }
                    } else if let failure {
                        ContentUnavailableView {
                            Label("图片暂不可用", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(verbatim: failure)
                        } actions: {
                            Button("重试") { retry += 1 }.buttonStyle(.bordered)
                        }
                    } else {
                        ProgressView("正在读取原图…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let file, active, let source = PhotosMediaSource(moment: file) {
                    PhotosMediaSaveButton(source: source, flat: true, permits: {
                        active && file.staging.ready(at: file.staging.url, confirmedBytes: file.byteCount)
                    }).id(file.id).padding(.vertical, 8)
                }
            }
            .navigationTitle("评论图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .task(id: "\(workspace.lease)-\(active)-\(retry)") {
                file = nil
                failure = nil
                guard active else { return }
                do {
                    let loaded = try await workspace.fetchMomentCommentMedia(
                        post: target.post,
                        commentIndex: target.commentIndex,
                        index: target.image.index,
                        kind: "image",
                        cacheKey: target.image.cacheKey,
                        preview: false
                    )
                    guard active, !Task.isCancelled else { return }
                    file = loaded
                } catch {
                    if active, !Task.isCancelled {
                        failure = (error as? MomentMediaFailure)?.message ?? "读取失败，请重试"
                    }
                }
            }
            .onChange(of: workspace.lease) { _, next in
                if next != target.lease { dismiss() }
            }
        }
    }
}

@MainActor
struct MomentCommentEmojiTile: View {
    let workspace: NativeWorkspace
    let post: MomentPost
    let commentIndex: UInt32
    let emoji: MomentCommentEmoji
    @Environment(\.scenePhase) private var scene
    @State private var frames: StickerFrames?
    @State private var stillImage: UIImage?
    @State private var loading = false
    @State private var failed = false
    @State private var retry = 0
    private var active: Bool { scene == .active && workspace.appInForeground && workspace.messageInboxForDisplay != nil }
    private var taskKey: String { "\(workspace.lease)-\(post.id)-\(post.version)-\(commentIndex)-\(emoji.index)-\(active)-\(retry)" }

    var body: some View {
        Group {
            if let frames {
                AnimatedSticker(frames: frames)
            } else if let stillImage {
                Image(uiImage: stillImage)
                    .resizable()
                    .scaledToFit()
            } else if loading {
                ProgressView()
                    .controlSize(.small)
            } else {
                VStack(spacing: 2) {
                    Image(systemName: failed ? "arrow.clockwise" : "face.smiling")
                        .font(.title3)
                        .foregroundStyle(.teal)
                    if !emoji.desc.isEmpty {
                        Text(verbatim: emoji.desc)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(width: 68, height: 68)
        .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture {
            if failed { retry += 1 }
        }
        .accessibilityLabel(emoji.desc.isEmpty ? "评论表情" : emoji.desc)
        .task(id: taskKey) {
            frames = nil
            stillImage = nil
            failed = false
            guard active, emoji.available else { return }
            loading = true
            defer { loading = false }
            do {
                let downloaded = try await workspace.fetchMomentCommentMedia(
                    post: post,
                    commentIndex: commentIndex,
                    index: emoji.index,
                    kind: "emoji",
                    cacheKey: emoji.md5.isEmpty ? nil : emoji.md5,
                    preview: false
                )
                guard active, !Task.isCancelled else { return }
                let data = try Data(contentsOf: downloaded.staging.url)
                if downloaded.kind == "sticker",
                   let decodedFrames = try? await StickerFrames.presentation(data, maxDisplayEdge: 144) {
                    guard active, !Task.isCancelled else { return }
                    frames = decodedFrames
                } else if let image = UIImage(data: data) {
                    stillImage = image
                } else {
                    failed = true
                }
            } catch {
                if active, !Task.isCancelled { failed = true }
            }
        }
    }
}
