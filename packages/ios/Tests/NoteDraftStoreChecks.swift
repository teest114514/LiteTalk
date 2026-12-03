import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

@MainActor @main
private enum NoteDraftStoreChecks {
    static func main() async throws {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: temporary) }

        let mine = NoteDraftStore(account: "fixture-note-a", directory: temporary)
        let other = NoteDraftStore(account: "fixture-note-b", directory: temporary)
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("native-client-rust/crates", isDirectory: true)
        let photo = sourceRoot.appendingPathComponent("wechat-media/tests/fixtures/progressive.jpg")
        let video = sourceRoot.appendingPathComponent("wechat-simulator/fixtures/sample.mp4")
        let blank = try mine.create(title: "出游笔记", blocks: [.init(text: "第一段"), .init(text: "第二段")])
        let withPhoto = try await mine.insertMedia(into: blank, from: photo, kind: .photo, at: 1)
        let mixed = try await mine.insertMedia(into: withPhoto, from: video, kind: .video, at: 2)
        precondition(mixed.blocks.map(\.kind) == [.text, .photo, .video, .text])
        try verify(mine.load(mixed.id) == mixed)
        try verify(other.list().isEmpty)
        try verify(other.load(mixed.id) == nil)

        let photoCopy = try mine.mediaURL(for: mixed.blocks[1], in: mixed)
        let videoCopy = try mine.mediaURL(for: mixed.blocks[2], in: mixed)
        try verify(mine.mediaURLs(in: mixed) == [mixed.blocks[1].id: photoCopy, mixed.blocks[2].id: videoCopy])
        try verify(photoCopy != photo && videoCopy != video)
        try verify(Data(contentsOf: photoCopy) == Data(contentsOf: photo))
        try verify(Data(contentsOf: videoCopy) == Data(contentsOf: video))
        do { _ = try other.mediaURL(for: mixed.blocks[1], in: mixed); preconditionFailure("cross-account preview") }
        catch NoteDraftStore.Issue.stale {}

        var edited = mixed
        edited.title = "Edited"
        edited.blocks.swapAt(1, 2)
        edited.blocks[0].text = "开头"
        let saved = try mine.save(edited)
        precondition(saved.revision != mixed.revision && saved.title == "Edited")
        precondition(saved.blocks.map(\.kind) == [.text, .video, .photo, .text])
        try verifyUploadSnapshot(mine: mine, other: other, before: mixed, saved: saved, photo: photoCopy,
                                 video: videoCopy, temporary: temporary)
        do { _ = try mine.save(mixed); preconditionFailure("stale edit") }
        catch NoteDraftStore.Issue.stale {}
        do { _ = try mine.mediaURLs(in: mixed); preconditionFailure("stale preview list") }
        catch NoteDraftStore.Issue.stale {}
        do { try mine.delete(mixed); preconditionFailure("stale deletion") }
        catch NoteDraftStore.Issue.stale {}

        let wrongFormat = temporary.appendingPathComponent("image.mp4")
        try manager.copyItem(at: photo, to: wrongFormat)
        do { _ = try await mine.insertMedia(into: saved, from: wrongFormat, kind: .video); preconditionFailure("wrong container") }
        catch NoteDraftStore.Issue.invalidMedia {}
        let symlink = temporary.appendingPathComponent("symlink.jpg")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: photo)
        do { _ = try await mine.insertMedia(into: saved, from: symlink, kind: .photo); preconditionFailure("symlink accepted") }
        catch NoteDraftStore.Issue.invalidMedia {}

        let tooLarge = temporary.appendingPathComponent("big.mp4")
        try Data().write(to: tooLarge)
        let sparse = try FileHandle(forWritingTo: tooLarge)
        try sparse.truncate(atOffset: UInt64(NoteDraft.MediaKind.video.maxBytes + 1))
        try sparse.close()
        do { _ = try await mine.insertMedia(into: saved, from: tooLarge, kind: .video); preconditionFailure("media limit") }
        catch NoteDraftStore.Issue.limit {}

        var calls = 0
        do {
            _ = try await mine.insertMedia(into: saved, from: photo, kind: .photo) {
                calls += 1
                return calls == 1
            }
            preconditionFailure("scene/account permission changed during copy")
        } catch NoteDraftStore.Issue.unavailable {}
        precondition(calls == 2)
        try verify(mine.load(saved.id) == saved)
        let liveFiles = try manager.contentsOfDirectory(atPath: photoCopy.deletingLastPathComponent().path)
        precondition(liveFiles.count == 2 && !liveFiles.contains(where: { $0.hasPrefix(".stage-") }))

        let another = try mine.create()
        var injected = another
        injected.blocks.append(saved.blocks[1])
        do { _ = try mine.save(injected); preconditionFailure("reused another note's media") }
        catch NoteDraftStore.Issue.invalidDraft {}
        try mine.delete(another)

        var removed = saved
        removed.blocks.remove(at: 2)
        let shortened = try mine.save(removed)
        precondition(!manager.fileExists(atPath: photoCopy.path) && manager.fileExists(atPath: videoCopy.path))
        try mine.delete(shortened)
        precondition(!manager.fileExists(atPath: videoCopy.path))
        try verify(mine.list().isEmpty)
        precondition(manager.fileExists(atPath: photo.path) && manager.fileExists(atPath: video.path))

        let cloudSized = try mine.create(blocks: [.init(text: "café")])
        var equivalent = cloudSized
        equivalent.blocks[0].text = "cafe\u{301}"
        do { _ = try mine.cloudUploadSnapshot(equivalent); preconditionFailure("exact saved text bytes") }
        catch NoteDraftStore.Issue.stale {}

        let largeButLocal = temporary.appendingPathComponent("local-only.mp4")
        try manager.copyItem(at: video, to: largeButLocal)
        let writer = try FileHandle(forWritingTo: largeButLocal)
        let initial = try writer.seekToEnd()
        let padded = UInt64(NoteDraftStore.maxCloudAttachmentBytes + 1)
        var boxSize = UInt32(padded - initial).bigEndian
        try writer.write(contentsOf: withUnsafeBytes(of: &boxSize) { Data($0) } + Data("free".utf8))
        try writer.truncate(atOffset: padded)
        try writer.close()
        let localOnly = try await mine.insertMedia(into: cloudSized, from: largeButLocal, kind: .video)
        do { _ = try mine.cloudUploadSnapshot(localOnly); preconditionFailure("ordinary upload cap") }
        catch NoteDraftStore.Issue.limit {}
        try verify(mine.load(localOnly.id) == localOnly)

        try await verifyCompatibleSources(mine: mine, other: other, photo: photo, video: video,
                                          temporary: temporary)
        try verifyDraftLink(mine: mine, other: other)
        try verifyLocationReferences(mine: mine, other: other)
        try verifyStructuredDraft(mine: mine, other: other)
        try await verifyOpaquePDF(mine: mine, other: other, temporary: temporary)
        print("Note draft checks passed: text/photo/video order, same-account preview, import validation, permission revocation, revisions and cleanup.")
        print("Cloud upload snapshot checks passed: immutable ordered metadata, stale/no-side-effects rejection, required private attachments and ordinary size cap.")
    }

    private static func verifyCompatibleSources(mine: NoteDraftStore, other: NoteDraftStore, photo: URL,
                                                video: URL, temporary: URL) async throws {
        let jpeg = CloudFavoriteNoteUploadAssetFormat(extension: "jpeg", kind: .image)
        let heif = CloudFavoriteNoteUploadAssetFormat(extension: "heif", kind: .image)
        let mov = CloudFavoriteNoteUploadAssetFormat(extension: "mov", kind: .video)
        let m4v = CloudFavoriteNoteUploadAssetFormat(extension: "m4v", kind: .video)
        precondition(jpeg?.requiresCompatibilityCopy == false && jpeg?.wireFormat == .jpg)
        precondition(heif?.requiresCompatibilityCopy == true && heif?.wireFormat == .jpg)
        precondition(mov?.requiresCompatibilityCopy == true && mov?.wireFormat == .mp4 && m4v?.wireFormat == .mp4)
        precondition(heif?.isPermittedSourceSize(25 * 1024 * 1024) == true &&
                     heif?.isPermittedSourceSize(25 * 1024 * 1024 + 1) == false)
        precondition(mov?.isPermittedSourceSize(128 * 1024 * 1024) == true &&
                     mov?.isPermittedSourceSize(128 * 1024 * 1024 + 1) == false &&
                     mov?.isPermittedSourceSize(0) == false)
        precondition(CloudFavoriteNoteUploadAssetFormat(extension: "mov", kind: .image) == nil &&
                     CloudFavoriteNoteUploadAssetFormat(extension: "heic", kind: .video) == nil)

        let heicURL = temporary.appendingPathComponent("compatibility.heic")
        let movURL = temporary.appendingPathComponent("compatibility.mov")
        guard let source = CGImageSourceCreateWithURL(photo as CFURL, nil),
              let photoEncoder = CGImageDestinationCreateWithURL(heicURL as CFURL,
                  UTType.heic.identifier as CFString, 1, nil),
              let export = AVAssetExportSession(asset: AVURLAsset(url: video), presetName: AVAssetExportPresetPassthrough),
              export.supportedFileTypes.contains(.mov) else { preconditionFailure("fixture encoders unavailable") }
        CGImageDestinationAddImageFromSource(photoEncoder, source, 0, nil)
        precondition(CGImageDestinationFinalize(photoEncoder))
        if #available(macOS 15.0, iOS 18.0, *) {
            try await export.export(to: movURL, as: .mov)
        } else {
            export.outputURL = movURL
            export.outputFileType = .mov
            await export.export()
            precondition(export.status == .completed)
        }
        // A valid free atom makes the local MOV larger than the exact-wire cap.
        // A reviewed MP4 copy may be smaller, but the exact source remains local.
        let writer = try FileHandle(forWritingTo: movURL)
        let initial = try writer.seekToEnd()
        let padded = UInt64(NoteDraftStore.maxCloudAttachmentBytes + 1)
        var size = UInt32(padded - initial).bigEndian
        try writer.write(contentsOf: withUnsafeBytes(of: &size) { Data($0) } + Data("free".utf8))
        try writer.truncate(atOffset: padded)
        try writer.close()
        let text = NoteDraft.Block(text: "图片和视频")
        let draft = try mine.create(blocks: [text])
        let image = try await mine.insertMedia(into: draft, from: heicURL, kind: .photo)
        let mixed = try await mine.insertMedia(into: image, from: movURL, kind: .video)
        let snapshot = try mine.cloudUploadSnapshot(mixed)
        guard snapshot.blocks.count == 3, case .media(let photoAsset) = snapshot.blocks[1],
              case .media(let videoAsset) = snapshot.blocks[2] else { preconditionFailure("ordered snapshot") }
        try verify(snapshot.blocks[0] == .text(id: text.id, value: text.text))
        try verify(photoAsset.fileExtension == "heic" && videoAsset.fileExtension == "mov" &&
                   videoAsset.byteCount == Int(padded))
        try verify(Data(contentsOf: photoAsset.url) == Data(contentsOf: heicURL))
        try verify(Data(contentsOf: videoAsset.url) == Data(contentsOf: movURL))
        try verify(mine.load(mixed.id) == mixed)
        do { _ = try other.cloudUploadSnapshot(mixed); preconditionFailure("cross-account compatibility source") }
        catch NoteDraftStore.Issue.stale {}
        print("Compatible source checks passed: typed HEIF/MOV bounds and byte-exact, ordered local draft originals.")
    }

    private static func verifyUploadSnapshot(mine: NoteDraftStore, other: NoteDraftStore, before: NoteDraft,
                                             saved: NoteDraft, photo: URL, video: URL, temporary: URL) throws {
        let manager = FileManager.default
        let snapshot = try mine.cloudUploadSnapshot(saved)
        precondition(snapshot.account == "fixture-note-a" && snapshot.draftID == saved.id &&
                     snapshot.revision == saved.revision && snapshot.title == "Edited")
        let photoSize = try photo.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let videoSize = try video.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard case let .media(attachmentPhoto) = snapshot.blocks[2],
              case let .media(attachmentVideo) = snapshot.blocks[1] else { preconditionFailure("expected assets") }
        precondition(snapshot.blocks.count == 4)
        precondition(snapshot.blocks[0] == .text(id: saved.blocks[0].id, value: "开头") &&
                     snapshot.blocks[3] == .text(id: saved.blocks[3].id, value: "第二段"))
        precondition(attachmentPhoto.id == saved.blocks[2].id && attachmentPhoto.kind == .photo &&
                     attachmentPhoto.url == photo && attachmentPhoto.fileExtension == "jpg" &&
                     attachmentPhoto.byteCount == photoSize)
        precondition(attachmentVideo.id == saved.blocks[1].id && attachmentVideo.kind == .video &&
                     attachmentVideo.url == video && attachmentVideo.fileExtension == "mp4" &&
                     attachmentVideo.byteCount == videoSize)

        do { _ = try mine.cloudUploadSnapshot(before); preconditionFailure("stale snapshot") }
        catch NoteDraftStore.Issue.stale {}
        do { _ = try other.cloudUploadSnapshot(saved); preconditionFailure("cross-account snapshot") }
        catch NoteDraftStore.Issue.stale {}
        let untouchedBase = temporary.appendingPathComponent("uninitialized", isDirectory: true)
        let untouched = NoteDraftStore(account: "fixture-note-a", directory: untouchedBase)
        do { _ = try untouched.cloudUploadSnapshot(saved); preconditionFailure("nonexistent draft") }
        catch NoteDraftStore.Issue.stale {}
        precondition(!manager.fileExists(atPath: untouchedBase.path))

        var dirty = saved
        dirty.title = "Unsaved"
        do { _ = try mine.cloudUploadSnapshot(dirty); preconditionFailure("unsaved title") }
        catch NoteDraftStore.Issue.stale {}
        let empty = try mine.create(title: "Title alone", blocks: [.init(text: "  \n")])
        do { _ = try mine.cloudUploadSnapshot(empty); preconditionFailure("empty upload") }
        catch NoteDraftStore.Issue.invalidDraft {}
        try mine.delete(empty)

        let holding = temporary.appendingPathComponent("removed.jpg")
        try manager.moveItem(at: photo, to: holding)
        do { _ = try mine.cloudUploadSnapshot(saved); preconditionFailure("missing attachment omitted") }
        catch NoteDraftStore.Issue.invalidMedia {}
        try manager.moveItem(at: holding, to: photo)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: photo.path)
        do { _ = try mine.cloudUploadSnapshot(saved); preconditionFailure("non-private attachment admitted") }
        catch NoteDraftStore.Issue.invalidMedia {}
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: photo.path)
        try verify(mine.cloudUploadSnapshot(saved) == snapshot)
        try verify(mine.load(saved.id) == saved)
    }

    private static func verifyDraftLink(mine: NoteDraftStore, other: NoteDraftStore) throws {
        let link = NoteDraft.Block.link(text: "网页", address: "https://example.test/")
        let draft = try mine.create(blocks: [link])
        try verify(mine.load(draft.id) == draft)
        try verify(mine.cloudUploadSnapshot(draft).blocks ==
            [.link(id: link.id, text: "网页", address: "https://example.test/")])
        try verify(mine.mediaURLs(in: draft).isEmpty)
        do { _ = try other.cloudUploadSnapshot(draft); preconditionFailure("cross-account link draft") }
        catch NoteDraftStore.Issue.stale {}
        var changed = draft
        changed.blocks[0].linkAddress = "https://example.test/another"
        do { _ = try mine.cloudUploadSnapshot(changed); preconditionFailure("before review sync") }
        catch NoteDraftStore.Issue.stale {}
        changed.blocks[0].linkAddress = "weixin://example.test/"
        do { _ = try mine.save(changed); preconditionFailure("unsupported URL") }
        catch NoteDraftStore.Issue.invalidDraft {}
        try mine.delete(draft)
    }

    private static func verifyLocationReferences(mine: NoteDraftStore, other: NoteDraftStore) throws {
        let reference = CloudFavoriteLocationReference(id: 11, sequence: 32)
        let block = NoteDraft.Block.location(reference)
        let draft = try mine.create(blocks: [block])
        try verify(mine.load(draft.id) == draft)
        try verify(mine.cloudUploadSnapshot(draft).blocks == [.location(id: block.id, reference: reference)])
        try verify(mine.mediaURLs(in: draft).isEmpty)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(block)) as! [String: Any]
        let savedReference = encoded["locationReference"] as! [String: Any]
        try verify(Set(savedReference.keys) == ["id", "sequence"])
        try verify(savedReference["id"] as? Int == 11 && savedReference["sequence"] as? Int == 32 &&
                   encoded["text"] as? String == "" && encoded["location_revision"] == nil)
        do { _ = try other.cloudUploadSnapshot(draft); preconditionFailure("cross-account reference") }
        catch NoteDraftStore.Issue.stale {}
        for invalid in [CloudFavoriteLocationReference(id: 0, sequence: 32), .init(id: 11, sequence: 0)] {
            do { _ = try mine.create(blocks: [.location(invalid)]); preconditionFailure("unverified reference") }
            catch NoteDraftStore.Issue.invalidDraft {}
        }
        var dirty = draft
        dirty.blocks[0].text = "location block must not carry potentially stale labels"
        do { _ = try mine.save(dirty); preconditionFailure("extra location metadata") }
        catch NoteDraftStore.Issue.invalidDraft {}
        try mine.delete(draft)
        let many = try mine.create(blocks: (1...17).map { _ in .location(reference) })
        do { _ = try mine.cloudUploadSnapshot(many); preconditionFailure("too many location objects") }
        catch NoteDraftStore.Issue.limit {}
        try mine.delete(many)
    }

    private static func verifyStructuredDraft(mine: NoteDraftStore, other: NoteDraftStore) throws {
        let oldBlock = try JSONDecoder().decode(NoteDraft.Block.self, from: Data("""
        {"id":"5c530ed0-8a0f-44ab-b7c4-e34099516590","kind":"text","text":"旧草稿"}
        """.utf8))
        try verify(oldBlock.kind == .text && oldBlock.checked == nil)
        let line = NoteDraft.Block.divider()
        let onlyDivider = try mine.create(blocks: [line])
        try verify(mine.cloudUploadSnapshot(onlyDivider).blocks == [.divider(id: line.id)])
        try mine.delete(onlyDivider)
        let task = NoteDraft.Block.todo(text: "出门", checked: false)
        let draft = try mine.create(blocks: [oldBlock, line, task])
        let snap = try mine.cloudUploadSnapshot(draft)
        try verify(snap.blocks == [.text(id: oldBlock.id, value: oldBlock.text), .divider(id: line.id),
                                   .todo(id: task.id, text: "出门", checked: false)])
        try verify(mine.load(draft.id) == draft)
        var edit = draft
        edit.blocks.swapAt(0, 2)
        edit.blocks[0].checked = true
        do { _ = try mine.cloudUploadSnapshot(edit); preconditionFailure("unsaved check-state") }
        catch NoteDraftStore.Issue.stale {}
        let changed = try mine.save(edit)
        try verify(changed.revision != draft.revision)
        try verify(mine.cloudUploadSnapshot(changed).blocks.first == .todo(id: task.id, text: "出门", checked: true))
        do { _ = try other.cloudUploadSnapshot(changed); preconditionFailure("cross-account task draft") }
        catch NoteDraftStore.Issue.stale {}
        for invalid: NoteDraft.Block in [.todo(text: "   ", checked: false), .todo(text: "two\nlines", checked: true)] {
            do { _ = try mine.create(blocks: [invalid]); preconditionFailure("invalid todo draft") }
            catch NoteDraftStore.Issue.invalidDraft {}
        }
        var invalidFlags = changed
        invalidFlags.blocks[0].checked = nil
        do { _ = try mine.save(invalidFlags); preconditionFailure("missing todo state") }
        catch NoteDraftStore.Issue.invalidDraft {}
        invalidFlags = changed
        invalidFlags.blocks[1].text = "divider carries no text"
        do { _ = try mine.save(invalidFlags); preconditionFailure("divider accepts no data") }
        catch NoteDraftStore.Issue.invalidDraft {}
        try mine.delete(changed)
    }

    private static func verifyOpaquePDF(mine: NoteDraftStore, other: NoteDraftStore, temporary: URL) async throws {
        let base = try mine.create()
        let name = "行程.PDF"
        let source = temporary.appendingPathComponent(name)
        var bytes = Data("%PDF-2.0\r\n".utf8)
        bytes.append(Data(repeating: 0x61, count: 300))
        bytes.append(Data("%%EOF".utf8))
        // Exercise the disk scan when the marker crosses a backward chunk boundary.
        bytes.append(Data(repeating: 0x20, count: 64 * 1024 - 2))
        try bytes.write(to: source)
        let draft = try await mine.insertMedia(into: base, from: source, kind: .pdf)
        try verify(draft.blocks.count == 1 && draft.blocks[0].kind == .pdf && draft.blocks[0].originalName == name)
        let stored = try mine.load(draft.id)!
        try verify(stored == draft)
        let snapshot = try mine.cloudUploadSnapshot(stored)
        guard case .media(let attachment) = snapshot.blocks[0] else { preconditionFailure("PDF block expected") }
        try verify(attachment.kind == .pdf && attachment.fileExtension == "pdf" && attachment.originalName == name)
        try verify(attachment.byteCount == bytes.count && attachment.url.lastPathComponent != name)
        try verify(Data(contentsOf: attachment.url) == bytes)
        try Data("provider file changed".utf8).write(to: source)
        try verify(Data(contentsOf: attachment.url) == bytes)
        do { _ = try other.cloudUploadSnapshot(stored); preconditionFailure("cross-account PDF") }
        catch NoteDraftStore.Issue.stale {}
        do { _ = try await mine.insertMedia(into: draft, from: source, kind: .pdf); preconditionFailure("non-PDF bytes") }
        catch NoteDraftStore.Issue.invalidMedia {}
        let badName = temporary.appendingPathComponent(" lead.pdf")
        try bytes.write(to: badName)
        do { _ = try await mine.insertMedia(into: draft, from: badName, kind: .pdf); preconditionFailure("unsafe basename") }
        catch NoteDraftStore.Issue.invalidMedia {}
        let badEOF = temporary.appendingPathComponent("embedded-marker.pdf")
        try (bytes + Data("not trailing".utf8)).write(to: badEOF)
        do { _ = try await mine.insertMedia(into: draft, from: badEOF, kind: .pdf); preconditionFailure("no trailing EOF") }
        catch NoteDraftStore.Issue.invalidMedia {}
        try verify(mine.load(draft.id) == draft)
        try mine.delete(draft)
        try verify(!FileManager.default.fileExists(atPath: attachment.url.path))
    }

    private static func verify(_ value: @autoclosure () throws -> Bool) throws {
        let result = try value()
        precondition(result)
    }
}
