import Foundation
import UniformTypeIdentifiers

@main
private enum AttachmentProvidersChecks {
    static func main() async throws {
        if CommandLine.arguments.contains("--video") {
            let mp4 = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_video)
            let video = provider(.mpeg4Movie, name: "clip", bytes: mp4)
            let batch = try ProviderAttachmentBatch([video], allowDisk: false)
            let items = try await batch.read()
            guard items.count == 1, case .video(let clip) = items[0] else {
                preconditionFailure("movie should enter video review")
            }
            precondition(clip.payload.seconds > 0 && !clip.payload.poster.isEmpty && clip.payload.original == nil)
            print("Attachment provider video check passed: a temporary movie becomes a reviewed playback copy.")
            return
        }
        let jpeg = try RustSync.result(maximum: 1024 * 1024, copy: xm_demo_picture)
        let pdfBytes = Data("%PDF-1.7\n% synthetic attachment\n%%EOF\n".utf8)
        let document = provider(.pdf, name: "example", bytes: pdfBytes)
        let picture = provider(.jpeg, name: "photo", bytes: jpeg)
        let batch = try ProviderAttachmentBatch([document, picture], allowDisk: false)
        let items = try await batch.read()
        guard items.count == 2, case .file(.ordinary(let file)) = items[0],
              case .picture(let photo) = items[1] else { preconditionFailure("import must preserve item order and type") }
        precondition(file.name == "example.pdf" && file.bytes == pdfBytes && photo.picture.original == nil)

        do {
            _ = try ProviderAttachmentBatch([provider(.url, name: nil, bytes: Data("https://example.com".utf8))],
                                            allowDisk: false)
            preconditionFailure("website URLs must not be loaded as attachments")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .invalidSelection)
        }

        let privateFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("not granted by the provider".utf8).write(to: privateFile)
        defer { try? FileManager.default.removeItem(at: privateFile) }
        let ungranted = provider(.fileURL, name: nil, bytes: privateFile.dataRepresentation)
        do {
            _ = try ProviderAttachmentBatch([ungranted], allowDisk: false)
            preconditionFailure("a serialized file URL is not a grant")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .invalidSelection)
        }

        let invalidPhoto = provider(.jpeg, name: "bad.jpg", bytes: Data("not an image".utf8))
        do {
            let partial = try ProviderAttachmentBatch([document, invalidPhoto], allowDisk: false)
            _ = try await partial.read()
            preconditionFailure("one bad image must not admit a partial draft")
        } catch let issue as ConversationFileImport.Issue {
            precondition(issue == .item(2, .picture))
        }

        let revoked = try ProviderAttachmentBatch([picture], allowDisk: false)
        revoked.cancel()
        do {
            _ = try await revoked.read()
            preconditionFailure("cancelled data must not reach the draft")
        } catch is CancellationError {}
        print("Attachment provider checks passed: explicit payloads, order, URL rejection, atomic failure, and cancellation.")
    }

    private static func provider(_ type: UTType, name: String?, bytes: Data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { callback in
            callback(bytes, nil)
            return nil
        }
        return provider
    }
}
