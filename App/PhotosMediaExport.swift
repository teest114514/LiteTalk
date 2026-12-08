import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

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

    #if os(iOS)
    /// An explicitly labelled display derivative, never represented as an original.
    @MainActor static func displayStill(_ image: CGImage) throws -> PhotosMediaSource {
        guard image.width > 0, image.height > 0, image.width <= 32768, image.height <= 32768,
              UInt64(image.width) * UInt64(image.height) <= 32_000_000 else { throw FileChoiceError.tooLarge }
        let ratio = min(1, 1600 / Double(max(image.width, image.height)))
        let size = CGSize(width: max(1, Double(image.width) * ratio), height: max(1, Double(image.height) * ratio))
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let bytes = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
        }
        guard !bytes.isEmpty, bytes.count <= 8 * 1024 * 1024 else { throw FileChoiceError.tooLarge }
        let staging = try AttachmentStaging(name: "图片预览.jpg", boundary: .exact(UInt64(bytes.count)), readable: true)
        try staging.writeVerifiedPayload(bytes, maximum: 8 * 1024 * 1024)
        return .init(kind: .photo, url: staging.url, byteCount: UInt64(bytes.count), staging: staging)
    }

    @MainActor static func displayStill(fromData data: Data) throws -> PhotosMediaSource {
        guard let cgImage = UIImage(data: data)?.cgImage else { throw CocoaError(.fileReadCorruptFile) }
        return try displayStill(cgImage)
    }

    init?(moment: MomentDownloaded) {
        guard ["image", "video"].contains(moment.kind), moment.byteCount > 0,
              moment.staging.ready(at: moment.staging.url, confirmedBytes: moment.byteCount) else { return nil }
        self.init(kind: moment.kind == "video" ? .video : .photo, url: moment.staging.url,
                  byteCount: moment.byteCount, staging: moment.staging)
    }

    #endif

    init?(picture: StagedOriginalPicture) {
        guard picture.ready, picture.format == .jpg || picture.format == .png else { return nil }
        self.init(kind: .photo, url: picture.url, byteCount: picture.byteCount, staging: picture.staging)
    }

    init?(video: StagedVideo) {
        guard video.ready, ["mp4", "mov"].contains(video.url.pathExtension) else { return nil }
        self.init(kind: .video, url: video.url, byteCount: video.byteCount, staging: video.staging)
    }

    init?(channels: StagedChannelsVideo) {
        guard channels.ready, channels.url.pathExtension == "mp4" else { return nil }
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
struct PreviewStillSaveControl: View {
    let image: CGImage
    let permits: () -> Bool
    @State private var source: PhotosMediaSource?
    @State private var failed = false
    var body: some View {
        VStack(spacing: 3) {
            if let source { PhotosMediaSaveButton(source: source, permits: permits) }
            if failed { Text("预览副本暂时无法保存。").font(.caption).foregroundStyle(.secondary) }
            Text("保存当前预览副本，非原图；动图仅保存首帧。").font(.caption2).foregroundStyle(.secondary)
        }
        .task {
            guard permits(), !Task.isCancelled else { return }
            do { source = try PhotosMediaSource.displayStill(image) } catch { failed = true }
        }
        .onDisappear { source = nil }
    }
}

@MainActor
struct PhotosMediaSaveButton: View {
    let source: PhotosMediaSource
    var flat = false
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
                .modifier(PhotosSaveAppearance(flat: flat))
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
        .alert("保存这份媒体到「照片」？", isPresented: $confirming) {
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
private struct PhotosSaveAppearance: ViewModifier {
    let flat: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if flat { content.buttonStyle(.plain).padding(.horizontal, 16) }
        else { content.buttonStyle(.bordered) }
    }
}

@MainActor
enum BatchPhotosExporter {
    struct Outcome: Equatable {
        let saved: Int
        let failed: Int
        let permissionDenied: Bool
    }

    static func ensureAddPermission() async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if current == .authorized || current == .limited { return true }
        if current == .notDetermined {
            let requested = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return requested == .authorized || requested == .limited
        }
        return false
    }

    static func saveAll(_ sources: [PhotosMediaSource], permits: () -> Bool) async -> Outcome {
        guard await ensureAddPermission() else {
            return .init(saved: 0, failed: sources.count, permissionDenied: true)
        }
        var saved = 0
        var failed = 0
        for source in sources {
            guard !Task.isCancelled, permits(), source.ready else {
                failed += 1
                continue
            }
            do {
                defer { withExtendedLifetime(source) {} }
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(
                        with: source.kind == .photo ? .photo : .video,
                        fileURL: source.url,
                        options: options
                    )
                }
                saved += 1
            } catch {
                failed += 1
            }
        }
        return .init(saved: saved, failed: failed, permissionDenied: false)
    }
}
#endif
