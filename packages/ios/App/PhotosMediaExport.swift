import Foundation
import Observation

/// Holds the verified staging owner alive until the system Photos copy
/// completes. This cannot be made from a preview, remote URL, or raw file path.
struct PhotosMediaSource: Identifiable, Sendable {
    enum Kind: Sendable { case photo, video }

    let kind: Kind
    let url: URL
    let byteCount: UInt64
    private let staging: AttachmentStaging

    var id: UUID { staging.id }
    var ready: Bool { staging.ready(at: url, confirmedBytes: byteCount) }

    private init(kind: Kind, url: URL, byteCount: UInt64, staging: AttachmentStaging) {
        self.kind = kind
        self.url = url
        self.byteCount = byteCount
        self.staging = staging
    }

    init?(picture: StagedOriginalPicture) {
        guard picture.ready, picture.format == .jpg || picture.format == .png else { return nil }
        self.init(kind: .photo, url: picture.url, byteCount: picture.byteCount, staging: picture.staging)
    }

    init?(video: StagedVideo) {
        guard video.ready, ["mp4", "mov"].contains(video.url.pathExtension) else { return nil }
        self.init(kind: .video, url: video.url, byteCount: video.staging.expectedBytes, staging: video.staging)
    }

    init?(channels: StagedChannelsVideo) {
        guard channels.staging.ready, channels.url.pathExtension == "mp4" else { return nil }
        self.init(kind: .video, url: channels.url, byteCount: channels.byteCount, staging: channels.staging)
    }
}

enum PhotosAddPermission: Equatable { case notDetermined, allowed, denied }

@MainActor
protocol PhotosMediaAdding {
    var permission: PhotosAddPermission { get }
    func requestAddPermission() async -> PhotosAddPermission
    func add(_ source: PhotosMediaSource) async throws
}

@MainActor @Observable
final class PhotosMediaSave {
    enum Status: Equatable { case idle, authorizing, authorized, denied, saving, saved, unavailable, unconfirmed }

    private(set) var status: Status = .idle

    var canConfirm: Bool {
        switch status {
        case .idle, .authorized, .denied, .unavailable: return true
        case .authorizing, .saving, .saved, .unconfirmed: return false
        }
    }

    /// First-time authorization cannot also submit. The system prompt can
    /// change foreground ownership; the user confirms again on the preview.
    func confirm(_ source: PhotosMediaSource, permits: () -> Bool, using library: any PhotosMediaAdding) async {
        guard !Task.isCancelled, canConfirm else { return }
        guard permits(), source.ready else { status = .unavailable; return }
        switch library.permission {
        case .notDetermined:
            status = .authorizing
            let permission = await library.requestAddPermission()
            guard !Task.isCancelled, source.ready else { status = .unavailable; return }
            status = permission == .allowed ? .authorized : .denied
        case .denied:
            status = .denied
        case .allowed:
            guard permits(), source.ready, !Task.isCancelled else { status = .unavailable; return }
            status = .saving
            do {
                // Keep the descriptor and directory through the asynchronous
                // Photos transaction, even if the preview disappears.
                defer { withExtendedLifetime(source) {} }
                try await library.add(source)
                status = .saved
            } catch {
                // Do not assume a rejected or interrupted callback means
                // it is safe to create another asset.
                status = .unconfirmed
            }
        }
    }
}

#if os(iOS)
import Photos
import SwiftUI

@MainActor
private struct SystemPhotosMedia: PhotosMediaAdding {
    var permission: PhotosAddPermission {
        Self.permission(for: PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    func requestAddPermission() async -> PhotosAddPermission {
        Self.permission(for: await PHPhotoLibrary.requestAuthorization(for: .addOnly))
    }

    func add(_ source: PhotosMediaSource) async throws {
        guard source.ready, permission == .allowed else { throw CocoaError(.fileReadNoPermission) }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            request.addResource(with: source.kind == .photo ? .photo : .video,
                                fileURL: source.url, options: options)
        }
    }

    private static func permission(for status: PHAuthorizationStatus) -> PhotosAddPermission {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorized: return .allowed
        default: return .denied
        }
    }
}

@MainActor
struct PhotosMediaSaveButton: View {
    let source: PhotosMediaSource
    let permits: () -> Bool
    @Environment(\.scenePhase) private var scene
    @State private var operation = PhotosMediaSave()
    @State private var confirming = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if operation.canConfirm {
                Button {
                    guard scene == .active, permits(), source.ready else { return }
                    confirming = true
                } label: {
                    Label("保存到「照片」", systemImage: "photo.badge.arrow.down")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(scene != .active || !source.ready)
            }
            switch operation.status {
            case .idle: EmptyView()
            case .authorizing: ProgressView("等待系统授权…")
            case .authorized: Text("已允许添加，请再次点「保存到照片」。")
            case .denied: Text("没有「照片」添加权限。可在系统设置中授权，或改存到「文件」。")
            case .saving: ProgressView("正在保存到「照片」…")
            case .saved: Label("已保存到「照片」", systemImage: "checkmark.circle.fill")
            case .unavailable: Text("这份副本已不可保存。")
            case .unconfirmed: Text("未获保存成功确认。请先在「照片」中检查，不要重复保存。")
            }
        }
        .font(.footnote)
        .confirmationDialog("保存这份媒体到「照片」？", isPresented: $confirming, titleVisibility: .visible) {
            Button("保存到「照片」") {
                guard work == nil, scene == .active, permits(), source.ready else { return }
                work = Task {
                    defer { work = nil }
                    await operation.confirm(source, permits: { scene == .active && permits() },
                                            using: SystemPhotosMedia())
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将复制已校验的文件，可能保留拍摄时间和位置。若开启 iCloud 照片，副本可能由系统同步。")
        }
        .onChange(of: scene) { _, next in if next == .background { confirming = false } }
        .onDisappear {
            confirming = false
            work?.cancel()
        }
    }
}
#endif
