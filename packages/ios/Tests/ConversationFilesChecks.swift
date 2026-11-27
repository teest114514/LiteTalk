import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
private enum ConversationFilesChecks {
    static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        let movie = folder.appendingPathComponent("clip.mp4")
        let notes = folder.appendingPathComponent("notes.txt")
        let badPhoto = folder.appendingPathComponent("bad.jpg")
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let mp4 = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_video)
        try jpeg.write(to: photo)
        try mp4.write(to: movie)
        try Data("fixture notes".utf8).write(to: notes)
        try Data("invalid image".utf8).write(to: badPhoto)

        precondition(ConversationFileImport.kind(contentType: .plainText, pathExtension: "mp4") == .file)
        precondition(ConversationFileImport.kind(contentType: .data, pathExtension: "MOV") == .video)
        precondition(ConversationFileImport.kind(contentType: .jpeg, pathExtension: "dat") == .picture)
        precondition(ConversationFileImport.kind(contentType: .gif, pathExtension: "dat") == .picture)
        precondition(ConversationFileImport.kind(contentType: .data, pathExtension: "WEBP") == .picture)

        let items = try await ConversationFileImport.read([notes, movie, photo], mode: .automatic, allowDisk: false)
        precondition(items.count == 3)
        guard case .file(.ordinary(let file)) = items[0], case .video(let clip) = items[1],
              case .picture(let still) = items[2] else { preconditionFailure("selection order or media kind changed") }
        precondition(file.name == "notes.txt" && !clip.payload.poster.isEmpty && clip.payload.seconds > 0)
        precondition(clip.payload.original == nil && still.picture.original == nil)
        precondition(ConversationAttachmentDraft(items)?.items.map(\.id) == items.map(\.id))

        let unchanged = try await ConversationFileImport.read([photo, movie], mode: .originalFiles, allowDisk: false)
        guard case .file(.ordinary(let originalPhoto)) = unchanged[0],
              case .file(.ordinary(let originalMovie)) = unchanged[1] else { preconditionFailure("original-file mode converted media") }
        precondition(originalPhoto.bytes == jpeg && originalMovie.bytes == mp4)

        try await checkOriginalQuality(in: folder, photo: photo, movie: movie, notes: notes, jpeg: jpeg, mp4: mp4)

        do {
            _ = try await ConversationFileImport.read([notes, badPhoto], mode: .automatic, allowDisk: false)
            preconditionFailure("an invalid image should fail the whole selection")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .item(2, .picture))
        }
        do {
            _ = try await ConversationFileImport.read([photo, photo], mode: .automatic, allowDisk: false)
            preconditionFailure("duplicate selections should not reach review")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .invalidSelection)
        }
        let symlink = folder.appendingPathComponent("symlink.jpg")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: photo)
        do {
            _ = try await ConversationFileImport.read([symlink], mode: .automatic, allowDisk: false)
            preconditionFailure("a media type must not bypass the no-symlink rule")
        } catch let issue as ConversationFileImport.Issue {
            guard case .item(1, _) = issue else { preconditionFailure("invalid source should be reported by index") }
        }
        print("Files import checks passed: mixed quality, original bytes, GIF/WebP first frame, failed selection and no symlink traversal.")
    }

    private static func checkOriginalQuality(in folder: URL, photo: URL, movie: URL, notes: URL,
                                             jpeg: Data, mp4: Data) async throws {
        let gif = folder.appendingPathComponent("two.gif")
        let webp = folder.appendingPathComponent("two.webp")
        let gifData = NSMutableData()
        let encoder = CGImageDestinationCreateWithData(gifData, UTType.gif.identifier as CFString, 2, nil)!
        let frameDelay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.12]] as CFDictionary
        for red in [CGFloat(0), CGFloat(1)] {
            let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(red: red, green: 0, blue: 1 - red, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
            CGImageDestinationAddImage(encoder, context.makeImage()!, frameDelay)
        }
        precondition(CGImageDestinationFinalize(encoder))
        try (gifData as Data).write(to: gif)
        // Two-frame synthetic WebP, also used by the Rust image fixture.
        let webpBytes = Data(base64Encoded: "UklGRoQAAABXRUJQVlA4WAoAAAACAAAACwAABwAAQU5JTQYAAAAAAAAAAABBTk1GKAAAAAAAAAAAAAsAAAcAAGQAAAJWUDhMDwAAAC8LwAEABxD9j/4HIqL/AQBBTk1GKAAAAAAAAAAAAAsAAAcAAGQAAABWUDhMDwAAAC8LwAEABxDR//4HIqL/AQA=")!
        try webpBytes.write(to: webp)

        let compressed = try await ConversationFileImport.read([gif, webp], mode: .automatic, allowDisk: false)
        precondition(compressed.count == 2)
        for item in compressed {
            guard case .picture(let still) = item else { preconditionFailure("animated source did not enter picture review") }
            precondition(still.firstFrameOnly && still.picture.original == nil)
        }
        let upgraded = try await ConversationFileImport.read([photo, movie, notes, gif, webp],
                                                              mode: .originalMedia, allowDisk: true)
        precondition(upgraded.count == 5)
        guard case .picture(let original) = upgraded[0], case .video(let originalMovie) = upgraded[1],
              case .file(.ordinary(let document)) = upgraded[2] else { preconditionFailure("quality must preserve attachment kind") }
        precondition(!original.picture.convertedToJPEG && !original.firstFrameOnly)
        let photoBytes = try Data(contentsOf: original.picture.original!.staging.url)
        let movieBytes = try Data(contentsOf: originalMovie.payload.original!.staging.url)
        precondition(photoBytes == jpeg && movieBytes == mp4 && document.bytes == Data("fixture notes".utf8))
        for item in upgraded.suffix(2) {
            guard case .picture(let still) = item, let original = still.picture.original else {
                preconditionFailure("converted original should be a staged JPEG")
            }
            precondition(still.firstFrameOnly && still.picture.convertedToJPEG)
            let bytes = try Data(contentsOf: original.staging.url)
            let decoded = CGImageSourceCreateWithData(bytes as CFData, nil)!
            precondition(CGImageSourceGetCount(decoded) == 1)
            let first = CGImageSourceCreateImageAtIndex(decoded, 0, nil)!
            precondition(first.width == 12 && first.height == 8)
        }
        let raw = try await ConversationFileImport.read([webp], mode: .originalFiles, allowDisk: false)
        guard case .file(.ordinary(let animatedFile)) = raw.first else { preconditionFailure("raw mode must preserve animation") }
        precondition(animatedFile.bytes == webpBytes)
        do {
            _ = try await ConversationFileImport.read([photo], mode: .originalMedia, allowDisk: false)
            preconditionFailure("offline demo must not admit original media")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .invalidSelection)
        }
    }
}
