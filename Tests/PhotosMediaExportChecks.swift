import CryptoKit
import Foundation

@MainActor
private final class FixturePhotosLibrary: PhotosMediaAdding {
    var permission: PhotosAddPermission
    private(set) var requests = 0
    private(set) var additions: [Data] = []
    var fail = false
    var pauseWrite = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ permission: PhotosAddPermission) { self.permission = permission }

    func requestAddPermission() async -> PhotosAddPermission {
        requests += 1
        permission = .allowed
        return permission
    }

    func add(_ source: PhotosMediaSource) async throws {
        precondition(source.ready)
        additions.append(try Data(contentsOf: source.url))
        if pauseWrite { await withCheckedContinuation { continuation = $0 } }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }

    var writing: Bool { continuation != nil }
    func finishWrite() { continuation?.resume(); continuation = nil }
}

@MainActor @main
private enum PhotosMediaExportChecks {
    static func main() async throws {
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let original = try stage(jpeg, as: .jpg)
        guard let photo = PhotosMediaSource(picture: original) else { preconditionFailure("verified JPEG not admitted") }
        precondition(photo.ready && photo.kind == .photo && photo.url == original.url)
        for unsupported in [OriginalPictureReceipt.Format.gif, .webp, .wxgf] {
            let candidate = try stage(jpeg, as: unsupported)
            precondition(PhotosMediaSource(picture: candidate) == nil)
        }

        let movie = try RustSync.result(maximum: OutgoingVideo.maxBytes, copy: xm_demo_video)
        let videoStaging = try VideoCopy(kind: .standard, byteCount: UInt64(movie.count)).makeStaging()
        try videoStaging.writeVerifiedPayload(movie, maximum: OutgoingVideo.maxBytes)
        let verifiedVideo = try StagedVideo(staging: videoStaging, kind: .standard, format: .mp4)
        let video = PhotosMediaSource(video: verifiedVideo)!
        precondition(video.ready && video.kind == .video && video.url == verifiedVideo.url)

        let library = FixturePhotosLibrary(.notDetermined)
        let session = PhotosMediaSave()
        await session.confirm(photo, permits: { false }, using: library)
        precondition(session.status == .unavailable && library.requests == 0 && library.additions.isEmpty)
        await session.confirm(photo, permits: { true }, using: library)
        precondition(session.status == .authorized && library.requests == 1 && library.additions.isEmpty)
        await session.confirm(photo, permits: { false }, using: library)
        precondition(session.status == .unavailable && library.additions.isEmpty)

        library.pauseWrite = true
        let first = Task { await session.confirm(photo, permits: { true }, using: library) }
        for _ in 0..<200 where !library.writing { await Task.yield() }
        precondition(library.writing && session.status == .saving)
        await session.confirm(photo, permits: { true }, using: library)
        precondition(library.additions == [jpeg])
        library.finishWrite()
        await first.value
        precondition(session.status == .saved && photo.ready)
        await session.confirm(photo, permits: { true }, using: library)
        precondition(library.additions == [jpeg])

        let denied = FixturePhotosLibrary(.denied)
        let deniedSession = PhotosMediaSave()
        await deniedSession.confirm(video, permits: { true }, using: denied)
        precondition(deniedSession.status == .denied && denied.requests == 0 && denied.additions.isEmpty)
        let uncertain = FixturePhotosLibrary(.allowed)
        uncertain.fail = true
        let uncertainSession = PhotosMediaSave()
        await uncertainSession.confirm(video, permits: { true }, using: uncertain)
        await uncertainSession.confirm(video, permits: { true }, using: uncertain)
        precondition(uncertainSession.status == .unconfirmed && uncertain.additions == [movie])

        // Same size and path, but no longer the verified inode.
        let moved = photo.url.deletingLastPathComponent().appendingPathComponent("quarantined.jpg")
        try FileManager.default.moveItem(at: photo.url, to: moved)
        try jpeg.write(to: photo.url)
        let pristineLibrary = FixturePhotosLibrary(.notDetermined)
        let isolated = PhotosMediaSave()
        await isolated.confirm(photo, permits: { true }, using: pristineLibrary)
        precondition(!photo.ready && isolated.status == .unavailable)
        precondition(pristineLibrary.requests == 0 && pristineLibrary.additions.isEmpty)
        print("Photos media checks passed: typed staging, add-only flow, fresh scope, saved bytes and duplicate suppression.")
    }

    private static func stage(_ data: Data, as format: OriginalPictureReceipt.Format) throws -> StagedOriginalPicture {
        let count = UInt64(data.count)
        let file = try StagedOriginalPicture.prepare(.known(count))
        try file.writeVerifiedPayload(data, maximum: Int(StagedOriginalPicture.maxBytes))
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return try .init(staging: file, receipt: .init(file: .init(byteCount: count, sha256: sha), format: format))
    }
}
