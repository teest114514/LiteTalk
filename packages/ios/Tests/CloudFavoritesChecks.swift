import Foundation

@MainActor
@main
private enum CloudFavoritesChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try verifyClassicVoiceNoteTextEdit()
        try verifyBatchDeleteSyncConfirmation(folder)
        try verifySingleFavoriteDeleteConfirmation(folder)
        try verifySingleFavoriteEditReadbackJournal(folder)
        try verifyMetadataIndexWorklistResume(folder)
        try verifyTodoNoteTextEdit(folder)
        try verifyStructuredNoteLinkStructure(folder)
        try verifyStructuredNoteLinkEdit(folder)
        try verifyStructuredNoteParagraphText(folder)
        try verifyStructuredNoteAssetLayout()
        try verifyInlineFavoriteSaveDiagnostics(folder)
        try verifySyncedNoteSearchMetadata(folder)
        try verifyNoteBodySearch()
        try verifyFavoriteDateSearch(folder)
        try verifyDurableContinuation(folder)
        try verifyNoteSaveDiagnostics(folder)
        try verifyLocationCopy(folder)
        try verifyNoteLinkStructure(folder)
        try verifyNoteParagraphStructure(folder)
        try verifyNoteBlockStructure(folder)
        try verifyNoteLinkEdit(folder)
        try verifyNoteLinks()
        try verifyNoteLocation()
        try verifyTodoNoteEdit(folder)
        try verifyCloudFavoriteTagIndex(folder)
        try verifyBatchDelete(folder)
        try verifyBatchTags(folder)
        try verifyStandaloneFavoriteOriginal()
        try verifyFavoriteChatRecord()
        let mine = CloudFavoritesCache(account: "fixture-cloud-one", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-cloud-two", directory: folder)
        let empty = try mine.load()
        let first = try mine.apply(.init(key: "AQ==", more: true, changes: [item(id: 1, seq: 4)]), against: empty)
        try check(first.favorites.map(\.id) == [1])
        try check(first.more && first.key == "AQ==")
        try check(other.load().favorites.isEmpty)
        let reopened = try mine.load()
        try check(first == reopened)
        do {
            _ = try mine.apply(.init(key: "Ag==", more: true, changes: [item(id: 2, seq: 1)]), against: empty)
            preconditionFailure("Old checkpoint must not replace the current inventory")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try mine.apply(.init(key: "AQ==", more: true, changes: []), against: first)
            preconditionFailure("Continuation must advance")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try mine.apply(.init(key: "Ag==", more: false, changes: [item(id: 1, seq: 4, note: "different")]), against: first)
            preconditionFailure("Conflicting same-sequence content must not commit")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(mine.load() == first)

        let second = try mine.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 1, seq: 5, deleted: true), item(id: 2, seq: 1)
        ]), against: first)
        try check(second.favorites.map(\.id) == [2])
        try check(!second.more)
        let third = try mine.apply(.init(key: "Aw==", more: false, changes: [item(id: 1, seq: 4)]), against: second)
        try check(third.favorites.map(\.id) == [2])
        try check(third.records[1]?.deleted == true)
        let end = try mine.apply(.init(key: "Aw==", more: false, changes: []), against: third)
        try check(end.favorites == third.favorites)
        try check(mine.load().key == "Aw==")
        try check(!CloudFavoritesCache.validKey("unchecked"))
        let review = try mine.begin(.saveText("private draft"))
        try check(review.target == nil)
        try check(mine.load().pending == review)
        try check(other.load().pending == nil)
        let fileContents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!fileContents.contains { $0.contains("private draft") })
        do {
            _ = try mine.begin(.delete(id: 2, sequence: 1))
            preconditionFailure("An uncertain operation must not allow a second write")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        let last = try mine.load()
        let synced = try mine.apply(.init(key: "BA==", more: false, changes: []), against: last)
        try check(synced.pending == review)
        do {
            try mine.finish(.init(operation: UUID(), kind: "save_text", target: nil))
            preconditionFailure("Only the exact attempt can release a write lock")
        } catch CloudFavoritesCache.Issue.changed {}
        try mine.finish(review)
        try check(mine.load().pending == nil)
        let url = "https://example.test/notes?a=1&b=2"
        let operation = UUID()
        let add = CloudFavoriteCommand.saveLink(title: "Example", address: url)
        let linkPayload = add.payload(operation: operation)
        try check(linkPayload["kind"] as? String == "save_link")
        try check(linkPayload["address"] as? String == url && linkPayload["id"] == nil)
        let linkReview = try mine.begin(add)
        try check(linkReview.kind == "save_link" && linkReview.target == nil)
        try mine.retainAcknowledgedSaveID(linkReview, id: 503)
        let pendingLink = try mine.load().pending!
        try check(pendingLink.operation == linkReview.operation && pendingLink.acknowledgedID == 503)
        do {
            try mine.finish(pendingLink, receipt: .init(outcome: .accepted, id: 504))
            preconditionFailure("A different readback ID must not clear the acknowledged save")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try mine.begin(add)
            preconditionFailure("Unverified acknowledged save must not automatically replay")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        try mine.acknowledgeUncertainty(pendingLink)
        try check(mine.load().pending == nil)
        let edit = CloudFavoriteCommand.editLink(id: 2, sequence: 99, title: "Edited", address: url)
        let editPayload = edit.payload(operation: operation)
        try check(editPayload["id"] as? UInt32 == 2 && editPayload["sequence"] as? UInt32 == 99)
        let editReview = try mine.begin(edit)
        try check(editReview.kind == "edit_link" && editReview.target == 2)
        try mine.finish(editReview)

        let input = CloudFavoriteTextNote(account: mine.account, draftID: UUID(), revision: UUID(),
                                          title: "private-note-title", paragraphs: ["private-note-body", "", "末段"])!
        let command = CloudFavoriteCommand.saveNote(input)
        let payload = command.payload(operation: operation)
        try check(payload["kind"] as? String == "save_note" && payload["operation"] as? String ==
                  operation.uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try check(payload["title"] as? String == "private-note-title")
        try check(payload["paragraphs"] as? [String] == input.paragraphs)
        try check(Set(payload.keys) == ["kind", "operation", "title", "paragraphs"])
        precondition(CloudFavoriteTextNote(account: mine.account, draftID: UUID(), revision: UUID(), title: "x",
            paragraphs: [String(repeating: "a", count: CloudFavoriteTextNote.maxBytes)]) == nil)
        precondition(CloudFavoriteTextNote(account: mine.account, draftID: UUID(), revision: UUID(), title: "title",
            paragraphs: ["  "]) == nil)
        precondition(CloudFavoriteTextNote(account: mine.account, draftID: UUID(), revision: UUID(), title: "",
            paragraphs: [String(repeating: "&", count: CloudFavoriteTextNote.maxBytes)]) == nil)
        do { _ = try other.begin(command); preconditionFailure("wrong account") }
        catch CloudFavoritesCache.Issue.changed {}
        let pendingNote = try mine.begin(command)
        try check(pendingNote.note?.draftID == input.draftID && pendingNote.note?.revision == input.revision)
        try check(mine.load().noteStatus(input.draftID) == .pending)
        do { try mine.finish(pendingNote); preconditionFailure("a note needs a receipt or explicit review") }
        catch CloudFavoritesCache.Issue.changed {}
        do { try mine.finish(pendingNote, receipt: .init(outcome: .accepted, id: nil)); preconditionFailure("no ID") }
        catch CloudFavoritesCache.Issue.invalidPage {}
        do { try mine.finish(pendingNote, receipt: .init(outcome: .needsReview, id: nil)); preconditionFailure("unknown") }
        catch CloudFavoritesCache.Issue.changed {}
        try check(mine.load().pending == pendingNote)
        let redacted = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!redacted.contains { $0.contains("private-note-title") || $0.contains("private-note-body") })
        try mine.finish(pendingNote, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(mine.load().noteStatus(input.draftID) == .available)
        let acceptedReview = try mine.begin(command)
        try mine.finish(acceptedReview, receipt: .init(outcome: .accepted, id: 93))
        let again = CloudFavoritesCache(account: mine.account, directory: folder)
        try check(again.load().pending == nil && again.load().noteStatus(input.draftID) == .confirmed)
        try check(again.load().noteDispositions?[input.draftID]?.favoriteID == 93)
        let revision = CloudFavoriteTextNote(account: mine.account, draftID: input.draftID, revision: UUID(),
                                             title: "changed", paragraphs: ["new revision"])!
        do { _ = try again.begin(.saveNote(revision)); preconditionFailure("a saved note can't duplicate registration") }
        catch CloudFavoritesCache.Issue.noteAlreadyHandled {}

        let unknown = CloudFavoriteTextNote(account: mine.account, draftID: UUID(), revision: UUID(),
                                            title: "", paragraphs: ["review later"])!
        let unknownReview = try again.begin(.saveNote(unknown))
        try again.retainAcknowledgedSaveID(unknownReview, id: 94)
        let acknowledged = try again.load().pending!
        try check(acknowledged.acknowledgedID == 94 && acknowledged.operation == unknownReview.operation)
        try check(again.load().noteStatus(unknown.draftID) == .pending)
        do { _ = try mine.begin(.saveNote(unknown)); preconditionFailure("unknown attempt cannot retransmit") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try again.finish(acknowledged, receipt: .init(outcome: .accepted, id: 95)); preconditionFailure("mismatched known ID") }
        catch CloudFavoritesCache.Issue.invalidPage {}
        try again.acknowledgeUncertainty(acknowledged)
        try check(again.load().pending == nil && again.load().noteStatus(unknown.draftID) == .unresolved)
        try check(again.load().noteDispositions?[unknown.draftID]?.acknowledgedID == 94)
        try check(again.load().noteDispositions?[unknown.draftID]?.favoriteID == nil)
        do { _ = try mine.begin(.saveNote(unknown)); preconditionFailure("review unlock does not allow retrying same draft") }
        catch CloudFavoritesCache.Issue.noteAlreadyHandled {}
        let follow = try mine.begin(.saveText("another independent operation"))
        try mine.finish(follow)

        // Mixed notes retain original/thumbnail order and share the same
        // durable same-draft deduplication with pure text notes.
        let mixedID = UUID()
        let media = [Data([1, 2, 3]), Data([4]), Data([5, 6]), Data([7])]
        let ordered: [CloudFavoriteMixedNote.Block] = [
            .text("mixed private body"), .asset(.png, original: 0, thumbnail: 1),
            .text(""), .asset(.mp4, original: 2, thumbnail: 3)
        ]
        func draft(_ blocks: [CloudFavoriteMixedNote.Block], _ bytes: [Data], title: String = "") -> CloudFavoriteMixedNote? {
            .init(account: mine.account, draftID: mixedID, revision: UUID(), title: title, blocks: blocks, media: bytes)
        }
        let untitledPhoto = draft([.asset(.jpg, original: 0, thumbnail: 1)], Array(media.prefix(2)))!
        let untitledVideo = draft([.asset(.mp4, original: 0, thumbnail: 1)], Array(media.prefix(2)))!
        try check(untitledPhoto.title.isEmpty && untitledVideo.title.isEmpty)
        let untitledPayload = CloudFavoriteCommand.saveMixedNote(untitledVideo).payload(operation: operation)
        let untitledBlocks = untitledPayload["blocks"] as! [[String: Any]]
        try check(untitledPayload["title"] as? String == "" && untitledBlocks.count == 1 &&
                  untitledBlocks[0]["kind"] as? String == "video" && untitledBlocks[0]["text"] == nil)
        try check(draft([.asset(.jpg, original: 0, thumbnail: 1)], Array(media.prefix(2)), title: "named") != nil)
        try check(draft([.asset(.jpg, original: 0, thumbnail: 1)], []) == nil)
        try check(draft([.text(" ")], Array(media.prefix(2))) == nil)
        try check(draft(ordered, media + [Data([8]), Data([9])]) == nil)
        try check(draft([ordered[0], .asset(.png, original: 2, thumbnail: 3),
                         .asset(.mp4, original: 0, thumbnail: 1)], media) == nil)
        try check(draft([ordered[0], .asset(.png, original: 0, thumbnail: 0)], Array(media.prefix(2))) == nil)
        try check(draft(ordered, [Data([1]), Data(count: CloudFavoriteMixedNote.maxThumbnailBytes + 1),
                                  Data([2]), Data([3])]) == nil)
        try check(draft(ordered, [Data(count: Int(CloudFavoriteNoteMedia.Kind.image.maxBytes) + 1),
                                  Data([1]), Data([2]), Data([3])]) == nil)
        try check(CloudFavoriteMixedNote.validText(title: "", paragraphs: []))
        try check(CloudFavoriteMixedNote.validText(title: "", paragraphs: ["  "]))
        try check(!CloudFavoriteMixedNote.validText(title: "", paragraphs: [String(repeating: "&", count: 8192)]))
        try check(CloudFavoriteMixedNote.Format(extension: "jpeg", kind: .image) == .jpg)
        try check(CloudFavoriteMixedNote.Format(extension: "mov", kind: .video) == nil)
        var pdf = Data("%PDF-1.7\r\n".utf8)
        pdf.append(Data(repeating: 0x6f, count: 250))
        pdf.append(Data("%%EOF\t\r\n".utf8))
        try check(FavoriteNotePDF.validEnvelope(pdf))
        var version2 = pdf
        version2.replaceSubrange(0..<9, with: "%PDF-2.0\n".utf8)
        try check(FavoriteNotePDF.validEnvelope(version2))
        var badVersion = pdf
        badVersion.replaceSubrange(0..<9, with: "%PDF-1.8\n".utf8)
        try check(!FavoriteNotePDF.validEnvelope(badVersion))
        var badHeader = pdf
        badHeader[8] = 32
        try check(!FavoriteNotePDF.validEnvelope(badHeader))
        try check(!FavoriteNotePDF.validEnvelope(pdf + Data([0])))
        try check(!FavoriteNotePDF.validEnvelope(Data("%PDF-1.7\n%%EOF".utf8)))
        let name = "Cafe\u{301} 行程.PDF"
        try check(FavoriteNotePDF.validName(name))
        for bad in [".pdf", " ../x.pdf", "a/b.pdf", "b\\c.pdf", "c:d.pdf", "x.PDF ", " x.pdf",
                    "x\u{202E}.pdf", "x\u{0007}.pdf", String(repeating: "界", count: 79) + ".pdf"] {
            try check(!FavoriteNotePDF.validName(bad))
        }
        let onlyFile = draft([.file(name: name, original: 0)], [pdf])!
        let filePayload = CloudFavoriteCommand.saveMixedNote(onlyFile).payload(operation: operation)
        let fileBlock = (filePayload["blocks"] as! [[String: Any]])[0]
        try check(Set(fileBlock.keys) == ["kind", "format", "name", "original"] &&
                  fileBlock["kind"] as? String == "file" && fileBlock["format"] as? String == "pdf" &&
                  fileBlock["original"] as? Int == 0 && fileBlock["thumbnail"] == nil)
        try check((fileBlock["name"] as! String).utf8.elementsEqual(name.utf8) && onlyFile.media == [pdf])
        let withPDF: [CloudFavoriteMixedNote.Block] = [
            .text("intro"), .asset(.jpg, original: 0, thumbnail: 1), .file(name: name, original: 2),
            .asset(.mp4, original: 3, thumbnail: 4)
        ]
        try check(draft(withPDF, Array(media.prefix(2)) + [pdf] + Array(media.suffix(2))) != nil)
        try check(draft([.file(name: name, original: 1)], [pdf]) == nil)
        try check(draft([.file(name: name, original: 0)], [pdf, Data([1])]) == nil)
        try check(draft([.file(name: "../x.pdf", original: 0)], [pdf]) == nil)
        try check(draft([.file(name: name, original: 0)], [badHeader]) == nil)
        try check(draft((0...16).map { .file(name: name, original: $0) }, Array(repeating: pdf, count: 17)) == nil)
        let structureOnly = draft([.todo(text: "采购", checked: false), .divider,
                                   .todo(text: "发邮件", checked: true)], [])!
        let structureWire = CloudFavoriteCommand.saveMixedNote(structureOnly).payload(operation: operation)
        let structureRows = structureWire["blocks"] as! [[String: Any]]
        try check(structureWire["kind"] as? String == "save_mixed_note" && structureOnly.media.isEmpty)
        try check(structureRows.map { $0["kind"] as? String } == ["todo", "divider", "todo"])
        try check(Set(structureRows[0].keys) == ["kind", "text", "checked"] &&
                  structureRows[0]["checked"] as? Bool == false && structureRows[2]["checked"] as? Bool == true)
        try check(Set(structureRows[1].keys) == ["kind"])
        try check(draft([.divider], []) != nil)
        try check(draft([.text("plain")], []) == nil)
        try check(draft([.divider], [Data([1])]) == nil)
        try check(draft([.divider, .file(name: name, original: 0), .todo(text: "下周", checked: true)], [pdf]) != nil)
        for invalid in ["", "    ", "双\n行", "双\r行", "双\u{85}行", "双\u{2028}行", "双\u{2029}行",
                        "bad\u{fffe}", "bad\u{0001}"] {
            try check(draft([.todo(text: invalid, checked: false)], []) == nil)
        }
        let fullTask = String(repeating: "a", count: 8192)
        try check(draft([.todo(text: fullTask, checked: true)], []) != nil)
        try check(draft([.todo(text: fullTask, checked: true)], [], title: "x") == nil)
        try check(draft([.todo(text: fullTask, checked: false), .text("x")], []) == nil)
        let mixed = CloudFavoriteCommand.saveMixedNote(draft(ordered, media)!)
        let mixedPayload = mixed.payload(operation: operation)
        try check(Set(mixedPayload.keys) == ["kind", "operation", "title", "blocks"])
        try check(mixedPayload["kind"] as? String == "save_mixed_note")
        let encoded = mixedPayload["blocks"] as! [[String: Any]]
        try check(encoded.map { $0["kind"] as? String } == ["text", "image", "text", "video"])
        try check(encoded[1]["format"] as? String == "png" && encoded[1]["original"] as? Int == 0)
        try check(encoded[3]["format"] as? String == "mp4" && encoded[3]["thumbnail"] as? Int == 3)
        do { _ = try other.begin(mixed); preconditionFailure("wrong account for mixed draft") }
        catch CloudFavoritesCache.Issue.changed {}
        let mixedReview = try mine.begin(mixed)
        try check(mixedReview.kind == "save_mixed_note" && mixedReview.note?.draftID == mixedID)
        try check(again.load().noteStatus(mixedID) == .pending)
        let mixedRedacted = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!mixedRedacted.contains { $0.contains("mixed private body") })
        try mine.finish(mixedReview, receipt: .init(outcome: .accepted, id: 105))
        let converted = CloudFavoriteTextNote(account: mine.account, draftID: mixedID, revision: UUID(),
                                              title: "", paragraphs: ["no attachments this time"])!
        do { _ = try again.begin(.saveNote(converted)); preconditionFailure("mixed upload prevents pure duplicate") }
        catch CloudFavoritesCache.Issue.noteAlreadyHandled {}
        try check(again.load().noteDispositions?[mixedID]?.favoriteID == 105)

        let editableID: UInt32 = 390
        let editDigest = String(repeating: "a5", count: 32)
        func editableBody(_ sequence: UInt32, digest: String? = editDigest, blocks: [Int]? = [0, 2],
                          mediaLayout: Bool? = nil)
            throws -> CloudFavoriteNoteBody {
            var body: [String: Any] = [
                "id": editableID, "sequence": sequence,
                "blocks": [
                    ["kind": "text", "text": "first"],
                    ["kind": "image", "position": 1],
                    ["kind": "text", "text": "last"],
                    ["kind": "video", "position": 2]
                ]
            ]
            if let digest { body["editRevision"] = digest }
            if let blocks { body["editableTextBlocks"] = blocks }
            if let mediaLayout { body["editableMediaLayout"] = mediaLayout }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: body))
        }
        let editable = try editableBody(44)
        try check(editable.matches(id: editableID, sequence: 44) && editable.admittedEditableIndices == [0, 2])
        for invalid in [
            try editableBody(44, digest: nil),
            try editableBody(44, digest: editDigest.uppercased()),
            try editableBody(44, digest: editDigest + "f"),
            try editableBody(44, blocks: nil),
            try editableBody(44, blocks: [0, 0]),
            try editableBody(44, blocks: [0, 1]),
            try editableBody(44, blocks: [0, 3]),
            try editableBody(44, blocks: [0, 32])
        ] {
            try check(invalid.matches(id: editableID, sequence: 44) && invalid.admittedEditableIndices == nil)
            try check(CloudFavoriteNoteEdit(account: mine.account, body: invalid, updated: [0: "changed"]) == nil)
        }
        try check(CloudFavoriteNoteEdit(account: mine.account, body: editable, updated: [1: "do not replace an image"]) == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: editable, updated: [0: "first"]) == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: editable, updated: [0: " ", 2: ""]) == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: editable, updated: [0: "", 2: "last"]) != nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: editable, updated: [
            0: String(repeating: "x", count: CloudFavoriteTextNote.maxBytes), 2: "y"
        ]) == nil)
        let editNote = CloudFavoriteNoteEdit(account: mine.account, body: editable,
                                              updated: [2: "last\nchanged", 0: "private-edit-input"])!
        let editNoteCommand = CloudFavoriteCommand.editNote(editNote)
        let editNotePayload = editNoteCommand.payload(operation: operation)
        try check(Set(editNotePayload.keys) == ["kind", "operation", "id", "sequence", "edit_revision", "replacements"])
        try check(editNotePayload["kind"] as? String == "edit_note" && editNotePayload["edit_revision"] as? String == editDigest)
        try check(editNotePayload["id"] as? UInt32 == editableID && editNotePayload["sequence"] as? UInt32 == 44)
        let replacements = editNotePayload["replacements"] as! [[String: Any]]
        try check(replacements.map { $0["block"] as! Int } == [0, 2])
        try check(replacements[1]["text"] as? String == "last\nchanged")
        do { _ = try other.begin(editNoteCommand); preconditionFailure("wrong account for existing note edit") }
        catch CloudFavoritesCache.Issue.changed {}
        let editAttempt = try mine.begin(editNoteCommand)
        try check(again.load().pending?.target == editableID && again.load().pending?.expectedSequence == 44)
        try check(again.load().canEditNote(id: editableID, sequence: 44) == false)
        try check(other.load().canEditNote(id: editableID, sequence: 44))
        let editFileContents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!editFileContents.contains { $0.contains("private-edit-input") || $0.contains(editDigest) })
        do { try mine.finish(editAttempt); preconditionFailure("note edit needs receipt or explicit review") }
        catch CloudFavoritesCache.Issue.changed {}
        do { try mine.finish(editAttempt, receipt: .init(outcome: .accepted, id: editableID + 1)); preconditionFailure("wrong target") }
        catch CloudFavoritesCache.Issue.invalidPage {}
        do { try mine.finish(editAttempt, receipt: .init(outcome: .needsReview, id: editableID)); preconditionFailure("unknown must lock") }
        catch CloudFavoritesCache.Issue.changed {}
        do { _ = try mine.begin(editNoteCommand); preconditionFailure("unknown already in progress") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        try mine.acknowledgeUncertainty(editAttempt)
        try check(again.load().pending == nil && again.load().noteEditWatermarks?[editableID] == 44)
        do { _ = try again.begin(editNoteCommand); preconditionFailure("unknown consumed same sequence") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(!again.load().canEditNote(id: editableID, sequence: 43))
        let freshEdit = CloudFavoriteCommand.editNote(.init(account: mine.account, body: try editableBody(45),
                                                            updated: [0: "fresh content"])!)
        let freshAttempt = try mine.begin(freshEdit)
        try mine.finish(freshAttempt, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(again.load().canEditNote(id: editableID, sequence: 45))
        let acceptedEdit = try again.begin(freshEdit)
        try mine.finish(acceptedEdit, receipt: .init(outcome: .accepted, id: editableID))
        try check(again.load().noteEditWatermarks?[editableID] == 45)
        try check(!again.load().canEditNote(id: editableID, sequence: 45))
        try check(again.load().canEditNote(id: editableID, sequence: 46))

        let layoutBody = try editableBody(46, blocks: nil, mediaLayout: true)
        try check(layoutBody.admittedEditableIndices == nil && layoutBody.admittedMediaLayoutRevision == editDigest)
        try check(editableBody(46, digest: nil, mediaLayout: true).admittedMediaLayoutRevision == nil)
        try check(editableBody(46, mediaLayout: false).admittedMediaLayoutRevision == nil)
        typealias LayoutBlock = CloudFavoriteNoteAssetEdit.Block
        func reviewedLayout(_ proposed: [LayoutBlock], bytes: [Data] = [],
                            body: CloudFavoriteNoteBody = layoutBody) -> CloudFavoriteNoteAssetEdit? {
            .init(account: mine.account, body: body, layout: proposed, media: bytes)
        }
        let reordered: [LayoutBlock] = [.existing(1), .existing(0), .existing(2)]
        try check(reviewedLayout(reordered, body: editable) == nil)
        try check(reviewedLayout([.existing(0), .existing(1), .existing(2), .existing(3)]) == nil)
        try check(reviewedLayout([.existing(1), .existing(2), .existing(0)]) == nil)
        try check(reviewedLayout([.existing(1), .existing(0)]) == nil)
        try check(reviewedLayout([.existing(1), .existing(0), .existing(1), .existing(2)]) == nil)
        try check(reviewedLayout([.existing(1), .existing(0), .existing(2), .existing(64)]) == nil)
        try check(reviewedLayout(reordered, bytes: [Data([1]), Data([2])]) == nil)
        try check(reviewedLayout(reordered + [.asset(.png, original: 2, thumbnail: 3)],
                                 bytes: [Data([1]), Data([2])]) == nil)
        try check(reviewedLayout(reordered + [.asset(.png, original: 0, thumbnail: 0)],
                                 bytes: [Data([1]), Data([2])]) == nil)
        let orderedLayout: [LayoutBlock] = [.existing(1), .existing(0), .asset(.jpg, original: 0, thumbnail: 1),
                                            .existing(2), .asset(.mp4, original: 2, thumbnail: 3)]
        let layoutEdit = reviewedLayout(orderedLayout, bytes: media)!
        let layoutCommand = CloudFavoriteCommand.editNoteAssets(layoutEdit)
        let layoutPayload = layoutCommand.payload(operation: operation)
        try check(Set(layoutPayload.keys) == ["kind", "operation", "id", "sequence", "edit_revision", "layout"])
        try check(layoutPayload["kind"] as? String == "edit_note_assets" &&
                  layoutPayload["edit_revision"] as? String == editDigest)
        let layoutRows = layoutPayload["layout"] as! [[String: Any]]
        try check(layoutRows.map { $0["kind"] as! String } == ["existing", "existing", "image", "existing", "video"])
        try check(layoutRows[0]["block"] as? Int == 1 && layoutRows[4]["thumbnail"] as? Int == 3)
        try check(layoutCommand.binaryMedia == media && layoutCommand.expectedID == editableID)
        let noUpload = CloudFavoriteCommand.editNoteAssets(reviewedLayout(reordered)!)
        try check(noUpload.binaryMedia != nil && noUpload.binaryMedia?.isEmpty == true)
        let acceptedTextVersion = try editableBody(45, mediaLayout: true)
        do {
            _ = try again.begin(.editNoteAssets(reviewedLayout(reordered, body: acceptedTextVersion)!))
            preconditionFailure("a text edit and attachment edit share a version fence")
        } catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        let layoutAttempt = try again.begin(noUpload)
        try check(layoutAttempt.kind == "edit_note_assets" && layoutAttempt.target == editableID &&
                  layoutAttempt.expectedSequence == 46 && again.load().pending?.operation == layoutAttempt.operation)
        let concurrentText = CloudFavoriteCommand.editNote(.init(account: mine.account, body: try editableBody(46),
                                                                 updated: [0: "a change"])!)
        do { _ = try mine.begin(concurrentText); preconditionFailure("pending asset edit fences text edit") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        try again.acknowledgeUncertainty(layoutAttempt)
        do { _ = try mine.begin(concurrentText); preconditionFailure("asset edit consumed this version") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(again.load().noteEditWatermarks?[editableID] == 46)
        try check(again.load().canEditNote(id: editableID, sequence: 47))

        // A pure-media cloud body can allow layout edits independently of
        // text edit admission, but not a layout that has no content left.
        let onlyMediaBody = try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: Data("""
        {"id":390,"sequence":47,"editRevision":"\(editDigest)","editableMediaLayout":true,
         "blocks":[{"kind":"image","position":1},{"kind":"video","position":2}]}
        """.utf8))
        try check(onlyMediaBody.matches(id: editableID, sequence: 47))
        try check(onlyMediaBody.admittedMediaLayoutRevision == editDigest && onlyMediaBody.admittedEditableIndices == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: onlyMediaBody, updated: [0: "can't replace"]) == nil)
        try check(reviewedLayout([.existing(1), .existing(0)], body: onlyMediaBody) != nil)
        try check(reviewedLayout([.existing(0)], body: onlyMediaBody) != nil)
        try check(reviewedLayout([.asset(.png, original: 0, thumbnail: 1)], bytes: Array(media.prefix(2)),
                                 body: onlyMediaBody) != nil)
        try check(reviewedLayout([], body: onlyMediaBody) == nil)

        let existingPDFName = "已有说明.PDF"
        let pdfRow: [String: Any] = ["kind": "attachment", "attachmentType": "file", "title": existingPDFName,
                                     "format": "pdf", "byteCount": pdf.count, "openable": true]
        let leadingText = ["kind": "text", "text": "原文"]
        let trailingText = ["kind": "text", "text": "第二段"]
        func bodyWithPDF(_ blocks: [[String: Any]], editable: [UInt8] = [0, 3],
                         layout: Bool = true) throws -> CloudFavoriteNoteBody {
            let json: [String: Any] = ["id": editableID, "sequence": 48, "editRevision": editDigest,
                                       "editableMediaLayout": layout, "editableTextBlocks": editable, "blocks": blocks]
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let existingImage: [String: Any] = ["kind": "image", "position": 1]
        let pdfRows = [leadingText, pdfRow, existingImage, trailingText]
        let pdfBody = try bodyWithPDF(pdfRows)
        try check(!pdfBody.hasReadOnlyAttachments && pdfBody.admittedMediaLayoutRevision == editDigest)
        try check(pdfBody.admittedEditableIndices == [0, 3])
        try check(CloudFavoriteNoteEdit(account: mine.account, body: pdfBody, updated: [0: "修订"]) != nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: pdfBody, updated: [1: "不能替代 PDF"]) == nil)
        try check(bodyWithPDF(pdfRows, editable: [1]).admittedEditableIndices == nil)
        try check(bodyWithPDF(pdfRows, layout: false).admittedMediaLayoutRevision == nil)
        try check(reviewedLayout([.existing(1), .existing(0), .existing(2), .existing(3)], body: pdfBody)?.media == [])
        try check(reviewedLayout([.existing(0), .existing(2), .existing(3)], body: pdfBody) != nil)
        try check(reviewedLayout([.existing(3), .existing(1), .existing(0), .existing(2)], body: pdfBody) == nil)
        let addedPDF = LayoutBlock.file(name: name, original: 0)
        let revisionWithPDF = reviewedLayout([.existing(0), .existing(1), addedPDF,
                                              .asset(.jpg, original: 1, thumbnail: 2), .existing(3)],
                                             bytes: [pdf, media[0], media[1]], body: pdfBody)!
        let revisionWire = CloudFavoriteCommand.editNoteAssets(revisionWithPDF).payload(operation: UUID())
        let pdfLayoutRow = (revisionWire["layout"] as! [[String: Any]])[2]
        try check(revisionWire["kind"] as? String == "edit_note_assets" &&
                  Set(pdfLayoutRow.keys) == ["kind", "format", "name", "original"] &&
                  pdfLayoutRow["kind"] as? String == "file" && pdfLayoutRow["original"] as? Int == 0)
        try check((pdfLayoutRow["name"] as! String).utf8.elementsEqual(name.utf8))
        try check(reviewedLayout([.existing(0), addedPDF, .existing(3)], bytes: [pdf], body: pdfBody)?.media == [pdf])
        try check(reviewedLayout([.existing(0), addedPDF, .existing(3)], bytes: [badHeader], body: pdfBody) == nil)
        try check(reviewedLayout([.existing(0), addedPDF, .existing(3)], bytes: [pdf, pdf], body: pdfBody) == nil)
        try check(reviewedLayout([.existing(0), .file(name: "../file.pdf", original: 0),
                                  .existing(3)], bytes: [pdf], body: pdfBody) == nil)
        try check(reviewedLayout([.existing(0), addedPDF, .file(name: name, original: 0), .existing(3)],
                                 bytes: [pdf, pdf], body: pdfBody) == nil)
        let onlyPDF = try bodyWithPDF([pdfRow], editable: [])
        try check(reviewedLayout([], body: onlyPDF) == nil)
        try check(reviewedLayout([addedPDF], bytes: [pdf], body: onlyPDF) != nil)
        for overrides: [String: Any] in [
            ["openable": false], ["byteCount": 255], ["format": "zip"],
            ["title": "parent/unsafe.pdf"], ["attachmentType": "voice"]
        ] {
            let row = pdfRow.merging(overrides) { _, newer in newer }
            let readonly = try bodyWithPDF([leadingText, row], editable: [0])
            try check(readonly.hasReadOnlyAttachments && readonly.admittedMediaLayoutRevision == nil &&
                      readonly.admittedEditableIndices == nil)
        }
        let manyPDFs = try bodyWithPDF([leadingText] + Array(repeating: pdfRow, count: 16), editable: [0])
        let allRetained = (0...16).map { LayoutBlock.existing(UInt8($0)) }
        try check(reviewedLayout(allRetained + [addedPDF], bytes: [pdf], body: manyPDFs) == nil)
        try check(reviewedLayout(Array(allRetained.dropLast()) + [addedPDF], bytes: [pdf], body: manyPDFs) != nil)

        let structuredRead = try bodyWithPDF([
            leadingText, ["kind": "divider"],
            ["kind": "todo", "text": "已发布\n多行", "checked": true],
            ["kind": "todo", "text": "未完成", "checked": false],
            existingImage
        ], editable: [], layout: false)
        try check(structuredRead.matches(id: editableID, sequence: 48) && structuredRead.hasStructuralBlocks)
        try check(structuredRead.blocks[1] == .divider &&
                  structuredRead.blocks[2] == .todo(text: "已发布\n多行", checked: true) &&
                  structuredRead.blocks[3] == .todo(text: "未完成", checked: false) &&
                  structuredRead.blocks[4] == .image(position: 1))
        try check(structuredRead.admittedEditableIndices == nil && structuredRead.admittedMediaLayoutRevision == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: structuredRead, updated: [0: "不能写"]) == nil)
        try check(reviewedLayout([.existing(0), .existing(4)], body: structuredRead) == nil)
        for invalid: [String: Any] in [
            ["kind": "todo", "text": "missing checked"],
            ["kind": "todo", "text": "wrong checked", "checked": "true"],
            ["kind": "todo", "text": "unexpected data", "checked": true, "position": 1],
            ["kind": "divider", "id": "locator"], ["kind": "divider", "text": ""]
        ] {
            try check((try? bodyWithPDF([leadingText, invalid], editable: [0])) == nil)
        }

        let attachmentData = Data("""
        {"id":390,"sequence":49,"editRevision":"\(editDigest)","editableTextBlocks":[0],"editableMediaLayout":true,
         "blocks":[{"kind":"text","text":"untouched"},
                   {"kind":"attachment","attachmentType":"voice","title":"自己的语音","format":"silk","byteCount":21},
                   {"kind":"image","position":1},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"","format":null},
                   {"kind":"attachment","attachmentType":"file","title":"文档.pdf","format":"pdf","byteCount":4294967295},
                   {"kind":"video","position":2}]}
        """.utf8)
        let attachments = try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: attachmentData)
        try check(attachments.matches(id: editableID, sequence: 49) && attachments.hasReadOnlyAttachments)
        try check(attachments.blocks[0] == .text("untouched") && attachments.blocks[2] == .image(position: 1) &&
                  attachments.blocks[5] == .video(position: 2))
        try check(attachments.blocks[1] == .attachment(.init(kind: .voice, title: "自己的语音", format: "silk", byteCount: 21)))
        try check(attachments.blocks[3] == .attachment(.init(kind: .chatVoice, title: "", format: nil, byteCount: nil)))
        try check(attachments.blocks[4] == .attachment(.init(kind: .file, title: "文档.pdf", format: "pdf",
                                                             byteCount: UInt64(UInt32.max))))
        try check(attachments.admittedEditableIndices == nil && attachments.admittedMediaLayoutRevision == nil)
        try check(CloudFavoriteNoteEdit(account: mine.account, body: attachments, updated: [0: "changed"]) == nil)
        try check(reviewedLayout([.existing(0), .existing(1), .existing(2), .existing(3), .existing(4)],
                                 body: attachments) == nil)
        let attachmentJSON = String(decoding: attachmentData, as: UTF8.self)
        for (before, after) in [
            (#""format":"pdf""#, #""format":"pdf","url":"https://example.test""#),
            (#""format":"pdf""#, #""format":"pdf","id":"locator""#),
            (#""format":"pdf""#, #""format":"PDF""#),
            (#""format":"pdf""#, #""format":"video/mp4""#),
            (#""byteCount":4294967295"#, #""byteCount":4294967296"#),
            (#""byteCount":4294967295"#, #""byteCount":0"#),
            (#""attachmentType":"file""#, #""attachmentType":"video""#),
            ("文档.pdf", String(repeating: "文", count: 86))
        ] {
            let invalidAttachment = Data(attachmentJSON.replacingOccurrences(of: before, with: after).utf8)
            try check((try? JSONDecoder().decode(CloudFavoriteNoteBody.self, from: invalidAttachment)) == nil)
        }

        let inlineSource = """
        {"id":390,"sequence":50,"resourceRevision":"\(editDigest)","editRevision":"\(editDigest)",
         "blocks":[{"kind":"attachment","attachmentType":"file","title":"plain.pdf","format":"pdf","byteCount":40,"openable":true},
                   {"kind":"attachment","attachmentType":"voice","title":"语音","format":"silk","byteCount":21,"openable":true},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"聊天","format":"silk","byteCount":21,"openable":true},
                   {"kind":"attachment","attachmentType":"voice","title":"原始音频","format":"amr","byteCount":21,"openable":true},
                   {"kind":"attachment","attachmentType":"file","title":"过大","byteCount":25165825,"openable":true},
                   {"kind":"attachment","attachmentType":"voice","title":"过大语音","format":"silk","byteCount":2097153,"openable":true},
                   {"kind":"attachment","attachmentType":"file","title":"无长度","openable":true},
                   {"kind":"attachment","attachmentType":"file","title":"不可导出","byteCount":10,"openable":false},
                   {"kind":"attachment","attachmentType":"file","title":"仅元数据","byteCount":10},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"过短","format":"silk","byteCount":10,"openable":true},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"过大","format":"silk","byteCount":2097153,"openable":true},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"其它格式","format":"amr","byteCount":21,"openable":true},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"无长度","format":"silk","openable":true},
                   {"kind":"attachment","attachmentType":"chat_voice","title":"未获准","format":"silk","byteCount":21,"openable":false}]}
        """
        let inlineBody = try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: Data(inlineSource.utf8))
        try check(inlineBody.matches(id: editableID, sequence: 50))
        try check(inlineBody.openableAttachment(at: 0)?.kind == .file &&
                  inlineBody.openableAttachment(at: 1)?.kind == .voice &&
                  inlineBody.openableAttachment(at: 0)?.revision == editDigest)
        let chatVoice = inlineBody.openableAttachment(at: 2)
        try check(chatVoice?.kind == .voice && chatVoice?.metadata.kind == .chatVoice &&
                  chatVoice?.revision == editDigest && inlineBody.hasReadOnlyAttachments)
        for index: UInt8 in Array(3...14) + [64] {
            try check(inlineBody.openableAttachment(at: index) == nil)
        }
        for invalidRevision in ["", editDigest.uppercased(), editDigest + "0"] {
            let modified = inlineSource.replacingOccurrences(of: editDigest, with: invalidRevision)
            let metadataOnly = try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: Data(modified.utf8))
            try check(metadataOnly.matches(id: editableID, sequence: 50) &&
                      metadataOnly.openableAttachment(at: 0) == nil && metadataOnly.openableAttachment(at: 2) == nil)
        }

        let data = Data("""
        {"id":2,"sequence":99,"deleted":false,"title":"Example","body":"","tags":[],
         "editableText":false,"editableLink":true,
         "rich":{"parts":[{"kind":1,"title":"","body":"example","original":false}],
                 "truncated":false,"link":"\(url)","noteDocument":false}}
        """.utf8)
        let record = try JSONDecoder().decode(CloudFavoriteRecord.self, from: data)
        try check(record.valid && record.rich.webAddress?.absoluteString == url)
        try check(record.rich.parts.first?.body == "example")
        let invalid = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"deleted\":false", with: "\"deleted\":true")
        try check(!JSONDecoder().decode(CloudFavoriteRecord.self, from: Data(invalid.utf8)).valid)
        let noteData = Data("""
        {"id":3,"sequence":10,"deleted":false,"title":"Note","body":"Summary","tags":[],
         "editableText":false,"editableLink":false,
         "rich":{"parts":[{"kind":1,"title":"","body":"Summary","original":false},
         {"kind":2,"title":"","body":"","format":"jpg","original":true,"byteCount":149},
         {"kind":4,"title":"","body":"","format":"mp4","original":true,"byteCount":900}],
         "truncated":false,"noteDocument":true}}
        """.utf8)
        let note = try JSONDecoder().decode(CloudFavoriteRecord.self, from: noteData)
        try check(note.valid && note.rich.noteDocument && !note.editableText)
        try check(note.rich.parts.map(\.kind) == [1, 2, 4])
        try check(note.rich.parts[1].byteCount == 149)
        let invalidNote = String(decoding: noteData, as: UTF8.self).replacingOccurrences(of: "149", with: "4294967296")
        try check(!JSONDecoder().decode(CloudFavoriteRecord.self, from: Data(invalidNote.utf8)).valid)
        try verifyCloudNoteBody()
        try verifyCloudNoteMedia()
        print("Cloud favorites cache, tag index, note body/media, mixed upload and in-place edit checks passed")
    }

    private static func verifyCloudNoteBody() throws {
        let decoder = JSONDecoder()
        func read(_ blocks: [[String: Any]], id: UInt32 = 3, sequence: UInt32 = 10) throws -> CloudFavoriteNoteBody {
            let response = try JSONSerialization.data(withJSONObject: ["id": id, "sequence": sequence, "blocks": blocks])
            return try decoder.decode(CloudFavoriteNoteBody.self, from: response)
        }

        let types: [[String: Any]] = [
            ["kind": "text", "text": "先读 & <文本> 🪁"],
            ["kind": "video", "position": 2],
            ["kind": "text", "text": ""],
            ["kind": "image", "position": 1],
            ["kind": "text", "text": "最后一行\n第二行"],
        ]
        let ordered = try read(types)
        try check(ordered.matches(id: 3, sequence: 10))
        try check(!ordered.matches(id: 4, sequence: 10) && !ordered.matches(id: 3, sequence: 11))
        try check(ordered.blocks == [.text("先读 & <文本> 🪁"), .video(position: 2), .text(""),
                                     .image(position: 1), .text("最后一行\n第二行")])
        try check(!read(types, sequence: 0).matches(id: 3, sequence: 0))
        try check(!read(types, id: 0).matches(id: 0, sequence: 10))
        try check(!read([]).matches(id: 3, sequence: 10))
        try check(!read([["kind": "video", "position": 0]]).matches(id: 3, sequence: 10))
        try check(!read([["kind": "image", "position": 65]]).matches(id: 3, sequence: 10))
        try check(!read(Array(repeating: ["kind": "text", "text": "a"], count: 65)).matches(id: 3, sequence: 10))
        let full = String(repeating: "四", count: (64 * 1024) / 3)
        try check(read([["kind": "text", "text": full]]).matches(id: 3, sequence: 10))
        try check(!read([["kind": "text", "text": full], ["kind": "text", "text": "多"]])
            .matches(id: 3, sequence: 10))
        for invalid in [
            ["kind": "image", "position": 1, "url": "https://example.test"] as [String: Any],
            ["kind": "video", "position": 1, "text": "unexpected"],
            ["kind": "html", "text": "<iframe>"],
        ] {
            do {
                _ = try read([invalid])
                preconditionFailure("Native note body accepts only its declared inert shape")
            } catch is DecodingError {}
        }
    }

    private static func verifyLocationCopy(_ folder: URL) throws {
        let account = "fixture-location-copy"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let reference = CloudFavoriteLocationReference(id: 611, sequence: 18)
        func summary(kind: Int32 = 6, seq: UInt32 = 18, deleted: Bool = false) -> CloudFavorite {
            .init(id: 611, sequence: seq, type: kind, updated: 1, deleted: deleted, title: "", preview: "")
        }
        try check(summary().locationCopyReference == reference)
        try check(summary(kind: 18).locationCopyReference == nil && summary(seq: 0).locationCopyReference == nil &&
                  summary(deleted: true).locationCopyReference == nil)
        let token = String(repeating: "a1", count: 32)
        let place: [String: Any] = ["latitude": 22.567123, "longitude": 114.0345,
                                     "name": "保密地点名称", "address": "保密地点地址"]
        func source(id: UInt32 = 611, seq: UInt32 = 18, revision: String? = token,
                    location: [String: Any]? = place, deleted: Bool = false) throws -> CloudFavoriteRecord {
            var rich: [String: Any] = ["parts": [], "truncated": false, "noteDocument": false]
            if let location { rich["location"] = location }
            var data: [String: Any] = ["id": id, "sequence": seq, "deleted": deleted, "title": "", "body": "",
                                       "editableLink": false, "editableText": false, "rich": rich]
            if let revision { data["locationCopyRevision"] = revision }
            return try JSONDecoder().decode(CloudFavoriteRecord.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let detail = try source()
        let location = CloudFavoriteLocationCopy(account: account, reference: reference, record: detail)!
        try check(location.reference == reference && location.revision == token && location.location.name == "保密地点名称")
        for invalid in [
            try source(id: 612), try source(seq: 17), try source(seq: 19), try source(revision: nil),
            try source(revision: token.uppercased()), try source(revision: "short"), try source(location: nil),
            try source(deleted: true), try source(location: place.merging(["name": "a\u{206f}b"]) { _, new in new }),
            try source(location: place.merging(["latitude": 91]) { _, new in new })
        ] {
            try check(CloudFavoriteLocationCopy(account: account, reference: reference, record: invalid) == nil)
        }
        try check(CloudFavoriteLocationCopy(account: account, reference: .init(id: 611, sequence: 0), record: detail) == nil)
        let other = CloudFavoriteLocationCopy(account: "other-copy-account", reference: reference, record: detail)!
        func note(_ blocks: [CloudFavoriteMixedNote.Block], media: [Data] = []) -> CloudFavoriteMixedNote? {
            .init(account: account, draftID: UUID(), revision: UUID(), title: "", blocks: blocks, media: media)
        }
        let withLocation = note([.location(location)])!
        let command = CloudFavoriteCommand.saveMixedNote(withLocation)
        let rows = command.payload(operation: UUID())["blocks"] as! [[String: Any]]
        try check(rows.count == 1 && Set(rows[0].keys) == ["kind", "id", "sequence", "location_revision"])
        try check(rows[0]["kind"] as? String == "location" && rows[0]["id"] as? UInt32 == reference.id &&
                  rows[0]["sequence"] as? UInt32 == reference.sequence && rows[0]["location_revision"] as? String == token)
        try check(withLocation.media.isEmpty && command.binaryMedia?.isEmpty == true)
        try check(note([.location(other)]) == nil)
        try check(note([.location(location)], media: [Data([1])]) == nil)
        try check(note(Array(repeating: .location(location), count: 16)) != nil)
        try check(note(Array(repeating: .location(location), count: 17)) == nil)
        let jpeg = CloudFavoriteMixedNote.Block.asset(.jpg, original: 0, thumbnail: 1)
        let blob = [Data([1]), Data([2])]
        try check(note(Array(repeating: .location(location), count: 15) + [jpeg, .divider], media: blob) != nil)
        try check(note(Array(repeating: .location(location), count: 16) + [jpeg], media: blob) == nil)
        let baseline: [String: Any] = ["id": 950, "sequence": 9, "editRevision": token,
                                          "editableMediaLayout": true, "blocks": [
                                            ["kind": "text", "text": "Keep"],
                                            ["kind": "location", "location": place]
                                          ]]
        let existing = try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: baseline))
        func edit(_ layout: [CloudFavoriteNoteAssetEdit.Block], media: [Data] = []) -> CloudFavoriteNoteAssetEdit? {
            .init(account: account, body: existing, layout: layout, media: media)
        }
        let addLocation = CloudFavoriteNoteAssetEdit.Block.location(location)
        let keepText = CloudFavoriteNoteAssetEdit.Block.existing(0)
        let keepLocation = CloudFavoriteNoteAssetEdit.Block.existing(1)
        let replaceLocation = edit([keepText, addLocation])!
        let editCommand = CloudFavoriteCommand.editNoteAssets(replaceLocation)
        let editRows = editCommand.payload(operation: UUID())["layout"] as! [[String: Any]]
        try check(editRows[1]["location_revision"] as? String == token && editRows[1]["latitude"] == nil &&
                  editCommand.binaryMedia?.isEmpty == true && editCommand.expectedID == 950)
        try check(edit([keepText, .location(other)]) == nil)
        try check(edit([keepText, addLocation], media: blob) == nil)
        try check(edit([keepText, addLocation, .asset(.jpg, original: 0, thumbnail: 1)], media: blob) != nil)
        try check(edit([keepText, keepLocation] + Array(repeating: addLocation, count: 15)) != nil)
        try check(edit([keepText, keepLocation] + Array(repeating: addLocation, count: 16)) == nil)
        try check(edit([addLocation, keepLocation]) == nil)
        let journalEntry = try cache.begin(command)
        try check(journalEntry.note?.draftID == withLocation.draftID && journalEntry.kind == "save_mixed_note")
        let saved = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!saved.contains { $0.contains(token) || $0.contains("location_revision") ||
            $0.contains("保密地点地址") || $0.contains("保密地点名称") || $0.contains("22.567123") })
    }

    private static func verifyStructuredNoteLinkStructure(_ folder: URL) throws {
        typealias Edit = CloudFavoriteNoteLinkStructureEdit
        typealias Slot = CloudFavoriteNoteBody.LinkSlot
        let account = "fixture-structured-link-structure"
        let revision = String(repeating: "ae", count: 32)
        let first = Slot(block: 2, run: 0)
        let second = Slot(block: 4, run: 1)
        let todo: [String: Any] = ["kind": "todo", "text": "保留待办", "checked": true]
        let divider: [String: Any] = ["kind": "divider"]
        let image: [String: Any] = ["kind": "image", "position": 1]
        func run(_ text: String, _ address: String) -> [String: Any] { ["text": text, "address": address] }
        func link(_ runs: [[String: Any]]) -> [String: Any] { ["kind": "linked_text", "runs": runs] }
        let linkOnly = link([run("旧链接", "https://example.test/old")])
        let twoLinks = link([run("不在授权列表", "https://example.test/untouchable"),
                             run("保留显示文字", "https://example.test/also-old")])
        let blocks = [todo, divider, linkOnly, image, twoLinks]
        func read(_ rows: [[String: Any]] = blocks, slots: [Slot]? = [first, second],
                  append: Bool? = true, remove: Bool? = true, token: String? = revision,
                  seq: UInt32 = 65) throws -> CloudFavoriteNoteBody {
            var data: [String: Any] = ["id": 742, "sequence": seq, "blocks": rows]
            data["editableLinkSlots"] = slots?.map { ["block": $0.block, "run": $0.run] }
            data["editRevision"] = token
            data["canAppendLinks"] = append
            data["canRemoveLinks"] = remove
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let admitted = try read()
        try check(admitted.hasStructuralBlocks && admitted.matches(id: 742, sequence: 65))
        try check(admitted.admittedLinkStructureRevision == revision && admitted.admitsLinkAppend &&
                  admitted.admittedLinkRemovalSlots == [first, second])
        try check(admitted.admittedParagraphRevision == nil && admitted.admittedTodoRevision == nil &&
                  admitted.admittedMediaLayoutRevision == nil && admitted.admittedEditableIndices == nil)
        let addition = Edit.Value(text: "追加链接", address: "HTTPS://Example.Test:443/new")
        let actualAddition = Edit.Value(text: addition.text, address: "https://example.test/new")
        func make(_ body: CloudFavoriteNoteBody, add: [Edit.Value] = [], remove: [Slot: Bool] = [:]) -> Edit? {
            .init(account: account, body: body, additions: add, removals: remove)
        }
        let combined = make(admitted, add: [addition], remove: [second: true, first: false])!
        let command = CloudFavoriteCommand.editNoteLinkStructure(combined)
        let payload = command.payload(operation: UUID())
        let added = payload["link_additions"] as! [[String: Any]]
        let removed = payload["link_removals"] as! [[String: Any]]
        try check(combined.account == account && combined.id == 742 && combined.sequence == 65 &&
                  combined.revision == revision && combined.additions == [actualAddition])
        try check(combined.removals == [.init(slot: first, keepText: false), .init(slot: second, keepText: true)])
        try check(command.binaryMedia == nil && payload["kind"] as? String == "edit_note_link_structure")
        try check(Set(payload.keys) == ["operation", "kind", "id", "sequence", "edit_revision", "link_additions", "link_removals"] &&
                  payload["id"] as? UInt32 == 742 && payload["sequence"] as? UInt32 == 65 &&
                  payload["edit_revision"] as? String == revision)
        try check(added.count == 1 && Set(added[0].keys) == ["text", "address"] &&
                  added[0]["address"] as? String == actualAddition.address)
        try check(removed.count == 2 && removed.allSatisfy { Set($0.keys) == ["block", "run", "keep_text"] } &&
                  removed.map { $0["block"] as! Int } == [2, 4] && removed.map { $0["run"] as! Int } == [0, 1] &&
                  removed.map { $0["keep_text"] as! Bool } == [false, true])
        try check(admitted.blocks[0] == .todo(text: "保留待办", checked: true) && admitted.blocks[1] == .divider)

        for denied in [Slot(block: 0, run: 0), .init(block: 1, run: 0), .init(block: 3, run: 0),
                       .init(block: 4, run: 0), .init(block: 4, run: 2), .init(block: 64, run: 0)] {
            try check(make(admitted, remove: [denied: true]) == nil)
        }
        let unproved = try read(append: nil, remove: nil)
        try check(unproved.admittedLinkSlots == [first, second] && unproved.admittedLinkStructureRevision == nil)
        try check(make(unproved, add: [addition]) == nil && make(unproved, remove: [first: false]) == nil)
        let addOnly = try read(remove: false)
        try check(make(addOnly, add: [addition]) != nil && make(addOnly, remove: [first: true]) == nil)
        let removeOnly = try read(append: false)
        try check(make(removeOnly, remove: [first: false]) != nil && make(removeOnly, add: [addition]) == nil)
        let noSlots = try read(slots: nil, append: false)
        try check(noSlots.admittedLinkStructureRevision == nil && make(noSlots, remove: [first: true]) == nil)
        try check(make(read(token: nil), add: [addition]) == nil && make(read(seq: UInt32.max), remove: [first: true]) == nil)
        let voice: [String: Any] = ["kind": "attachment", "attachmentType": "voice", "title": "只读语音"]
        try check(make(read(blocks + [voice]), add: [addition]) == nil)

        let remainingTodo = try read([todo, divider, linkOnly], slots: [first])
        try check(make(remainingTodo, remove: [first: false]) != nil)
        try check(make(read([todo, divider], slots: nil), add: [addition]) != nil)
        let indexOne = Slot(block: 1, run: 0)
        let dividerOnly = try read([divider, linkOnly], slots: [indexOne])
        try check(make(dividerOnly, remove: [indexOne: false]) == nil)
        try check(make(dividerOnly, remove: [indexOne: true]) != nil) // The unwrapped label supplies summary text.
        try check(make(dividerOnly, add: [addition], remove: [indexOne: false]) != nil)
        try check(make(read([divider, linkOnly, image], slots: [indexOne]), remove: [indexOne: false]) == nil)
        let whitespaceTodo: [String: Any] = ["kind": "todo", "text": " \n ", "checked": false]
        try check(make(read([whitespaceTodo, divider, linkOnly], slots: [first]), remove: [first: false]) == nil)
        let longTodo: [String: Any] = ["kind": "todo", "text": String(repeating: "x", count: 65_532), "checked": false]
        try check(make(read([longTodo, divider], slots: nil), add: [addition]) == nil)

        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-structured-link-structure-other", directory: folder)
        do {
            _ = try other.begin(command)
            preconditionFailure("A different account cannot use the reviewed rich link slots")
        } catch CloudFavoritesCache.Issue.changed {}
        let newer = CloudFavorite(id: 742, sequence: 66, type: 18, updated: 1, deleted: false, title: "", preview: "")
        _ = try cache.apply(.init(key: "AQ==", more: false, changes: [newer]), against: cache.load())
        do {
            _ = try cache.begin(command)
            preconditionFailure("A stale rich link structure cannot overwrite a newer note")
        } catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(cache.load().pending == nil)
    }

    private static func verifyStructuredNoteLinkEdit(_ folder: URL) throws {
        typealias Edit = CloudFavoriteNoteLinkEdit
        typealias Slot = CloudFavoriteNoteBody.LinkSlot
        let account = "fixture-structured-note-link"
        let revision = String(repeating: "ad", count: 32)
        let first = Slot(block: 2, run: 1)
        let second = Slot(block: 5, run: 2)
        let raw = "HTTPS://Example.Test:443/original"
        let url = "https://example.test/keep-address"
        let later = "https://example.test/new"
        func run(_ text: String, _ address: String? = nil) -> [String: Any] {
            ["text": text, "address": address as Any? ?? NSNull()]
        }
        let blocks: [[String: Any]] = [
            ["kind": "text", "text": "普通段落"],
            ["kind": "todo", "text": "待处理", "checked": false],
            ["kind": "linked_text", "runs": [run("前置文字"), run("第一网址", raw), run("后续文字")]],
            ["kind": "divider"],
            ["kind": "image", "position": 1],
            ["kind": "linked_text", "runs": [run("未授权链接", url), run("与"), run("第二网址", url)]],
            ["kind": "todo", "text": "已处理", "checked": true]
        ]
        func read(_ rows: [[String: Any]] = blocks, slots: [Slot]? = [first, second], token: String? = revision,
                  seq: UInt32 = 63) throws -> CloudFavoriteNoteBody {
            var data: [String: Any] = ["id": 736, "sequence": seq, "blocks": rows]
            data["editableLinkSlots"] = slots?.map { ["block": $0.block, "run": $0.run] }
            data["editRevision"] = token
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let body = try read()
        try check(body.matches(id: 736, sequence: 63) && body.hasStructuralBlocks)
        try check(body.admittedLinkSlots == [first, second] && body.admittedLinkRevision == revision)
        let labelOnly = Edit.Value(text: "更新显示文字", address: raw)
        let addressOnly = Edit.Value(text: "第二网址", address: "HTTPS://Example.Test:443/new")
        let edit = Edit(account: account, body: body, updated: [second: addressOnly, first: labelOnly])!
        try check(edit.account == account && edit.id == 736 && edit.sequence == 63 && edit.revision == revision)
        try check(edit.updates == [
            .init(slot: first, value: labelOnly),
            .init(slot: second, value: .init(text: addressOnly.text, address: later))
        ])
        let command = CloudFavoriteCommand.editNoteLinks(edit)
        let payload = command.payload(operation: UUID())
        let updates = payload["link_updates"] as! [[String: Any]]
        try check(command.binaryMedia == nil && payload["kind"] as? String == "edit_note_links")
        try check(payload["id"] as? UInt32 == 736 && payload["sequence"] as? UInt32 == 63 &&
                  payload["edit_revision"] as? String == revision)
        try check(Set(payload.keys) == ["operation", "kind", "id", "sequence", "edit_revision", "link_updates"])
        try check(updates.allSatisfy { Set($0.keys) == ["block", "run", "text", "address"] })
        try check(updates.map { $0["block"] as! Int } == [2, 5] && updates.map { $0["run"] as! Int } == [1, 2])
        try check(updates[0]["address"] as? String == raw && updates[1]["address"] as? String == later)

        // Editing an existing link alone does not grant structure actions.
        try check(body.canAppendLinks == nil && body.canRemoveLinks == nil && !body.admitsLinkAppend &&
                  body.admittedLinkRemovalSlots == nil && body.admittedLinkStructureRevision == nil)
        try check(CloudFavoriteNoteLinkStructureEdit(account: account, body: body, additions: [labelOnly], removals: [:]) == nil)
        try check(CloudFavoriteNoteLinkStructureEdit(account: account, body: body, additions: [], removals: [first: true]) == nil)
        try check(CloudFavoriteNoteLinkStructureEdit(account: account, body: body, additions: [labelOnly], removals: [second: false]) == nil)

        // Direct todo/divider/media/plain-text targets, a nonlink run, and
        // an otherwise valid but unoffered URL cannot be selected.
        for slot in [Slot(block: 0, run: 0), .init(block: 1, run: 0), .init(block: 3, run: 0),
                     .init(block: 4, run: 0), .init(block: 2, run: 0), .init(block: 5, run: 0)] {
            try check(Edit(account: account, body: body, updated: [slot: labelOnly]) == nil)
        }
        for forged in [Slot(block: 1, run: 0), .init(block: 2, run: 0), .init(block: 3, run: 0),
                       .init(block: 4, run: 0), .init(block: 5, run: 128)] {
            try check(read(slots: [first, forged].sorted()).admittedLinkSlots == nil)
        }
        var unsafe = blocks
        unsafe[2] = ["kind": "linked_text", "runs": [run("保留"), run("旧链接", "javascript:alert(1)")]]
        for denied in [
            try read(slots: nil), try read(slots: []), try read(slots: [first, first]),
            try read(slots: [second, first]), try read(token: nil), try read(token: revision.uppercased()),
            try read(seq: 0), try read(seq: UInt32.max), try read(unsafe),
            try read(blocks + [["kind": "attachment", "attachmentType": "voice", "title": "仅可读取"]])
        ] {
            try check(denied.admittedLinkRevision == nil)
            try check(Edit(account: account, body: denied, updated: [first: labelOnly]) == nil)
        }
        try check(Edit(account: account, body: body, updated: [first: .init(text: " ", address: raw)]) == nil)
        try check(Edit(account: account, body: body, updated: [second: .init(text: addressOnly.text, address: "file:///etc/hosts")]) == nil)

        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-structured-note-link-other", directory: folder)
        do {
            _ = try other.begin(command)
            preconditionFailure("Rich-link review never authorizes a different account")
        } catch CloudFavoritesCache.Issue.changed {}
        let newer = CloudFavorite(id: 736, sequence: 64, type: 18, updated: 1, deleted: false, title: "", preview: "")
        _ = try cache.apply(.init(key: "AQ==", more: false, changes: [newer]), against: cache.load())
        do {
            _ = try cache.begin(command)
            preconditionFailure("The old exact link slots cannot overwrite a newer note")
        } catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(cache.load().pending == nil)
    }

    private static func verifyClassicVoiceNoteTextEdit() throws {
        let revision = String(repeating: "bf", count: 32)
        let account = "fixture-classic-voice-text-edit"
        let voice: [String: Any] = ["kind": "attachment", "attachmentType": "voice", "title": "保留录音",
                                     "format": "silk", "byteCount": 1024, "openable": true]
        let blocks: [[String: Any]] = [
            ["kind": "text", "text": "前面的段落"], voice,
            ["kind": "linked_text", "runs": [["text": "保持链接", "address": "https://example.invalid/"]]],
            ["kind": "image", "position": 1],
            ["kind": "text", "text": "后面的段落"]
        ]
        func read(_ rows: [[String: Any]] = blocks, indices: [UInt8]? = [0, 4],
                  resource: String? = revision, edit: String? = revision, sequence: UInt32 = 74) throws -> CloudFavoriteNoteBody {
            var data: [String: Any] = ["id": 553, "sequence": sequence, "blocks": rows, "editableMediaLayout": true,
                                       "editableLinkSlots": [["block": 2, "run": 0]],
                                       "canAppendLinks": true, "canRemoveLinks": true, "canInsertParagraphs": true,
                                       "removableParagraphs": [0], "insertableBlockKinds": ["text"]]
            data["editableTextBlocks"] = indices
            data["editRevision"] = edit
            data["resourceRevision"] = resource
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let allowed = try read()
        try check(allowed.matches(id: 553, sequence: 74) && allowed.hasReadOnlyAttachments && !allowed.hasStructuralBlocks)
        try check(allowed.requiresNonblankTextReplacements && allowed.admittedEditableIndices == [0, 4])
        try check(allowed.openableAttachment(at: 1)?.kind == .voice && allowed.openableAttachment(at: 1)?.revision == revision)
        try check(allowed.admittedLinkRevision == nil && allowed.admittedLinkStructureRevision == nil &&
                  allowed.admittedMediaLayoutRevision == nil && allowed.admittedParagraphRevision == nil &&
                  allowed.admittedBlockRevision == nil && allowed.admittedTodoRevision == nil)
        let value = CloudFavoriteNoteEdit(account: account, body: allowed, updated: [4: "再次核对", 0: "修改第一段"])!
        let payload = CloudFavoriteCommand.editNote(value).payload(operation: UUID())
        let replacements = payload["replacements"] as! [[String: Any]]
        try check(payload["id"] as? UInt32 == 553 && payload["sequence"] as? UInt32 == 74 &&
                  payload["edit_revision"] as? String == revision && payload["kind"] as? String == "edit_note")
        try check(replacements.map { $0["block"] as! Int } == [0, 4] &&
                  replacements.allSatisfy { Set($0.keys) == ["block", "text"] })
        for empty in ["", " ", "\t\n"] {
            try check(CloudFavoriteNoteEdit(account: account, body: allowed, updated: [0: empty, 4: "仍有文字"]) == nil)
        }
        for nonText: UInt8 in [1, 2, 3] {
            try check(CloudFavoriteNoteEdit(account: account, body: allowed, updated: [nonText: "不允许修改"]) == nil)
            try check(read(indices: [0, nonText]).admittedEditableIndices == nil)
        }
        let unproved = try read(indices: nil)
        try check(unproved.openableAttachment(at: 1)?.kind == .voice && unproved.admittedEditableIndices == nil)
        for denied in [
            try read(resource: nil), try read(edit: nil), try read(resource: String(repeating: "af", count: 32)),
            try read(edit: revision.uppercased()), try read(indices: [0, 0]), try read(sequence: 0)
        ] {
            try check(denied.admittedEditableIndices == nil)
            try check(CloudFavoriteNoteEdit(account: account, body: denied, updated: [0: "没有授权"]) == nil)
        }
        for mismatch: [String: Any] in [["attachmentType": "chat_voice"], ["format": "wav"], ["openable": false],
                                       ["byteCount": 0], ["byteCount": 2_097_153]] {
            var rows = blocks
            rows[1] = voice.merging(mismatch) { _, replacement in replacement }
            if (mismatch["byteCount"] as? Int) == 0 {
                try check((try? read(rows)) == nil)
            } else {
                try check(read(rows).admittedEditableIndices == nil)
            }
        }
        let ordinaryFile: [String: Any] = ["kind": "attachment", "attachmentType": "file", "title": "普通文件.txt",
                                            "format": "txt", "byteCount": 256, "openable": true]
        try check(read(blocks + [ordinaryFile]).admittedEditableIndices == nil)
    }

    private static func verifyStructuredNoteParagraphText(_ folder: URL) throws {
        let account = "fixture-structured-note-text"
        let revision = String(repeating: "ac", count: 32)
        let blocks: [[String: Any]] = [
            ["kind": "text", "text": "开头"],
            ["kind": "todo", "text": "第一件事", "checked": false],
            ["kind": "image", "position": 1],
            ["kind": "divider"],
            ["kind": "linked_text", "runs": [["text": "原样保留链接", "address": "https://example.invalid/"]]],
            ["kind": "attachment", "attachmentType": "file", "title": "说明.pdf", "format": "pdf",
             "byteCount": 256, "openable": true],
            ["kind": "video", "position": 2],
            ["kind": "text", "text": "末段"]
        ]
        func read(_ rows: [[String: Any]] = blocks, indices: [UInt8]? = [0, 7], token: String? = revision,
                  sequence: UInt32 = 61) throws -> CloudFavoriteNoteBody {
            var dto: [String: Any] = ["id": 731, "sequence": sequence, "blocks": rows]
            dto["editableTextBlocks"] = indices
            dto["editRevision"] = token
            if rows.count == blocks.count {
                dto["editableTodoBlocks"] = [1]
                dto["canInsertParagraphs"] = true
                dto["removableParagraphs"] = [0, 7]
            }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: dto))
        }
        let admitted = try read()
        try check(admitted.matches(id: 731, sequence: 61) && admitted.admittedEditableIndices == [0, 7])
        try check(admitted.hasStructuralBlocks && admitted.admittedTodoIndices == [1])
        try check(admitted.admittedLinkRevision == nil && admitted.admittedLinkStructureRevision == nil &&
                  admitted.admittedParagraphRevision == nil && admitted.admittedMediaLayoutRevision == nil)
        let edit = CloudFavoriteNoteEdit(account: account, body: admitted, updated: [7: "新末段", 0: "开头已修改\n不改变段落结构"])!
        let command = CloudFavoriteCommand.editNote(edit)
        let payload = command.payload(operation: UUID())
        let rows = payload["replacements"] as! [[String: Any]]
        try check(edit.account == account && edit.id == 731 && edit.sequence == 61 && edit.revision == revision)
        try check(payload["kind"] as? String == "edit_note" && payload["id"] as? UInt32 == 731 &&
                  payload["sequence"] as? UInt32 == 61 && payload["edit_revision"] as? String == revision)
        try check(rows.map { $0["block"] as! Int } == [0, 7] &&
                  rows.map { $0["text"] as! String } == ["开头已修改\n不改变段落结构", "新末段"])
        try check(rows.allSatisfy { Set($0.keys) == ["block", "text"] })
        try check(CloudFavoriteNoteEdit(account: account, body: admitted, updated: [0: "开头"]) == nil)
        for nonText: UInt8 in [1, 2, 3, 4, 5, 6, 64] {
            try check(CloudFavoriteNoteEdit(account: account, body: admitted, updated: [nonText: "伪造"]) == nil)
            let counterfeit = try read(indices: [0, nonText])
            try check(counterfeit.admittedEditableIndices == nil)
            try check(CloudFavoriteNoteEdit(account: account, body: counterfeit, updated: [0: "不应提交"]) == nil)
        }
        for blank in ["", " ", "\t\n", "\u{3000}"] {
            // Existing plain text/link content would remain, but this lane
            // may not erase any ordinary paragraph in a structured note.
            try check(CloudFavoriteNoteEdit(account: account, body: admitted, updated: [0: blank]) == nil)
            try check(CloudFavoriteNoteEdit(account: account, body: admitted, updated: [0: "新内容", 7: blank]) == nil)
        }
        for unadmitted in [
            try read(indices: nil), try read(indices: []), try read(indices: [0, 0]),
            try read(token: nil), try read(token: revision.uppercased()),
            try read(blocks + [["kind": "attachment", "attachmentType": "voice", "title": "无法安全编辑的语音"]])
        ] {
            try check(unadmitted.admittedEditableIndices == nil)
            try check(CloudFavoriteNoteEdit(account: account, body: unadmitted, updated: [0: "拒绝"]) == nil)
        }
        try check(CloudFavoriteNoteEdit(account: account, body: read(sequence: 0), updated: [0: "无效版本"]) == nil)

        let ordinary = try read([blocks[0], blocks[7]], indices: [0, 1])
        try check(!ordinary.hasStructuralBlocks)
        try check(CloudFavoriteNoteEdit(account: account, body: ordinary, updated: [0: ""]) != nil)
        try check(CloudFavoriteNoteEdit(account: account, body: ordinary, updated: [0: "", 1: " "]) == nil)

        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-structured-note-text-other", directory: folder)
        do {
            _ = try other.begin(command)
            preconditionFailure("Cross-account text edit must not be journaled")
        } catch CloudFavoritesCache.Issue.changed {}
        let newer = CloudFavorite(id: 731, sequence: 62, type: 18, updated: 1, deleted: false, title: "", preview: "")
        _ = try cache.apply(.init(key: "AQ==", more: false, changes: [newer]), against: cache.load())
        do {
            _ = try cache.begin(command)
            preconditionFailure("A prior reviewed body must not mutate a newer synchronized version")
        } catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(cache.load().pending == nil)
    }

    private static func verifyStructuredNoteAssetLayout() throws {
        typealias Layout = CloudFavoriteNoteAssetEdit
        let account = "fixture-structured-media-layout"
        let revision = String(repeating: "ab", count: 32)
        let blocks: [[String: Any]] = [
            ["kind": "text", "text": "原段落"],
            ["kind": "image", "position": 1],
            ["kind": "todo", "text": "采购清单", "checked": false],
            ["kind": "divider"],
            ["kind": "video", "position": 2],
            ["kind": "linked_text", "runs": [["text": "保留链接", "address": "https://example.invalid/"]]],
            ["kind": "todo", "text": "已经完成", "checked": true]
        ]
        func read(_ rows: [[String: Any]] = blocks, capability: Bool? = true, token: String? = revision,
                  sequence: UInt32 = 61) throws -> CloudFavoriteNoteBody {
            var dto: [String: Any] = ["id": 728, "sequence": sequence, "blocks": rows]
            dto["editableMediaLayout"] = capability
            dto["editRevision"] = token
            if rows.count == blocks.count { dto["editableTodoBlocks"] = [2, 6] }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: dto))
        }
        let body = try read()
        try check(body.matches(id: 728, sequence: 61) && body.admittedMediaLayoutRevision == revision)
        try check(body.admittedEditableIndices == nil && body.admittedTodoIndices == [2, 6])

        let move: [Layout.Block] = [.existing(4), .existing(0), .existing(2), .existing(1), .existing(3), .existing(5), .existing(6)]
        let reordered = Layout(account: account, body: body, layout: move, media: [])!
        try check(reordered.id == 728 && reordered.sequence == 61 && reordered.revision == revision && reordered.media.isEmpty)
        let added = Layout.Block.asset(.jpg, original: 0, thumbnail: 1)
        let bytes = [Data([0xff, 0xd8, 0xff, 0xd9]), Data([0xff, 0xd8, 0xff, 0xd9])]
        let appended = Layout(account: account, body: body, layout: move + [added], media: bytes)!
        try check(appended.media == bytes)
        let wire = CloudFavoriteCommand.editNoteAssets(appended).payload(operation: UUID())
        let payloadLayout = wire["layout"] as! [[String: Any]]
        try check(wire["kind"] as? String == "edit_note_assets" && wire["edit_revision"] as? String == revision &&
                  wire["id"] as? UInt32 == 728 && wire["sequence"] as? UInt32 == 61)
        try check(payloadLayout.dropLast().map { $0["block"] as! Int } == [4, 0, 2, 1, 3, 5, 6])
        try check(payloadLayout.dropLast().allSatisfy { Set($0.keys) == ["kind", "block"] })

        for missing: UInt8 in [0, 2, 3, 5, 6] {
            try check(Layout(account: account, body: body, layout: move.filter { $0 != .existing(missing) }, media: []) == nil)
        }
        let swapped: [Layout.Block] = [.existing(4), .existing(0), .existing(3), .existing(1), .existing(2), .existing(5), .existing(6)]
        try check(Layout(account: account, body: body, layout: swapped, media: []) == nil)
        try check(Layout(account: account, body: body, layout: move + [.existing(2)], media: []) == nil)
        try check(Layout(account: account, body: body, layout: move + [.existing(3)], media: []) == nil)
        try check(Layout(account: account, body: body, layout: move + [.existing(64)], media: []) == nil)
        try check(Layout(account: account, body: body, layout: move + [added], media: []) == nil)
        try check(Layout(account: account, body: body, layout: move, media: bytes) == nil)
        for unadmitted in [
            try read(capability: nil), try read(capability: false), try read(token: nil),
            try read(token: revision.uppercased()),
            try read(blocks + [["kind": "attachment", "attachmentType": "voice", "title": "只读语音"]])
        ] {
            try check(unadmitted.admittedMediaLayoutRevision == nil)
            try check(Layout(account: account, body: unadmitted, layout: move, media: []) == nil)
        }
        try check(Layout(account: account, body: read(sequence: 0), layout: move, media: []) == nil)

        let visuals: [[String: Any]] = (1...16).map { ["kind": "image", "position": $0] }
        let full = try read([blocks[2], blocks[3]] + visuals)
        let retainAll: [Layout.Block] = full.blocks.indices.map { .existing(UInt8($0)) }
        try check(Layout(account: account, body: full, layout: retainAll + [added], media: bytes) == nil)
        try check(Layout(account: account, body: full, layout: Array(retainAll.dropLast()) + [added], media: bytes) != nil)
    }

    private static func verifySyncedNoteSearchMetadata(_ folder: URL) throws {
        typealias Projection = CloudFavoriteNoteSearchProjection
        typealias Target = CloudFavoriteTagIndex.Target
        let projection = Projection(rows: ["研究计划 👩‍💻", "第二行\n补充\t备忘"], complete: false)
        let knownEmpty = Projection(rows: [], complete: true)
        let decoder = JSONDecoder()
        let old = try decoder.decode(CloudFavorite.self, from: Data("""
        {"id":21,"sequence":7,"type":18,"updated":1700000000,"deleted":false,
         "title":"集合","preview":"原摘要","tags":["工作"],"tagIndexed":true,
         "createdAt":1700000000,"creationIndexed":true}
        """.utf8))
        func note(id: UInt32 = 21, sequence: UInt32 = 7, type: Int32 = 18,
                  deleted: Bool = false, projection: Projection? = nil) -> CloudFavorite {
            .init(id: id, sequence: sequence, type: type, updated: 1_700_000_000, deleted: deleted,
                  title: deleted ? "" : "集合", preview: deleted ? "" : "原摘要",
                  tags: deleted ? nil : ["工作"], tagIndexed: deleted ? nil : true,
                  createdAt: !deleted && sequence > 0 ? 1_700_000_000 : nil,
                  creationIndexed: !deleted && sequence > 0 ? true : nil, noteSearch: projection)
        }
        let indexed = note(projection: projection)
        try check(old == note() && old.noteSearch == nil && !old.matchesSearch("研究计划"))
        try check(indexed.valid && indexed.noteSearch?.complete == false && projection.valid && knownEmpty.valid)
        try check(indexed.matchesSearch("研究计划", exactTag: "工作") && indexed.matchesSearch("补充"))
        try check(!indexed.matchesSearch("研究计划", exactTag: "家庭"))
        try check(indexed.matchesSearch("原摘要") && indexed.matchesSearch("笔记"))
        let defaultSearch = CloudFavoriteSearchFilter(query: "研究计划", types: [18], exactTag: "工作", dateRange: nil)
        try check(defaultSearch.matches(indexed) && !CloudFavoriteNoteBodySearch.admits(indexed, filter: defaultSearch))
        let separated = Projection(rows: ["研究", "计划"], complete: true)
        try check(!note(projection: separated).matchesSearch("研究计划"))
        try check(decoder.decode(CloudFavorite.self, from: JSONEncoder().encode(indexed)) == indexed)
        try check(Projection(rows: ["文\r\n字\t👩‍💻"], complete: true).valid)
        try check(Projection(rows: [String(repeating: "中", count: 170), "ab"], complete: false).valid)
        try check(Projection(rows: Array(repeating: "x", count: 12), complete: true).valid)
        for bad in [
            [""], [" 开头"], ["结尾\n"], ["中\u{1}文"], ["中\u{202e}文"], ["中\u{fffe}文"],
            [String(repeating: "中", count: 171)], [String(repeating: "中", count: 170), "abc"],
            Array(repeating: "a", count: 13)
        ] {
            try check(!Projection(rows: bad, complete: false).valid)
        }
        let invalidContexts = [note(sequence: 0, projection: projection), note(type: 1, projection: projection),
                               note(deleted: true, projection: projection)]
        for invalid in invalidContexts {
            try check(!invalid.valid && !invalid.matchesSearch("研究计划"))
        }
        try check(Projection(rows: ["é"], complete: true) != Projection(rows: ["e\u{301}"], complete: true))
        try check(note(projection: knownEmpty).valid && !note(projection: knownEmpty).matchesSearch("研究计划"))

        // Compare the encoder's real added field size through escaping,
        // not its maximum. Ordinary rows cannot borrow unused headroom.
        let baseLimit = 12 * 1024 * 1024
        let a = Projection(rows: ["中/\\\"文\t\n👩‍💻"], complete: false)
        let encoder = JSONEncoder()
        var budget = CloudFavoritesCache.Snapshot(account: "fixture-projection-budget")
        budget.records[21] = note()
        let withoutProjection = try encoder.encode(budget).count
        try check(CloudFavoritesCache.cacheSizeAllowed(baseLimit, snapshot: budget))
        try check(!CloudFavoritesCache.cacheSizeAllowed(baseLimit + 1, snapshot: budget))
        budget.records[21] = note(projection: a)
        let contributed = try encoder.encode(budget).count - withoutProjection
        try check(CloudFavoritesCache.cacheSizeAllowed(baseLimit + contributed, snapshot: budget, encoder: encoder))
        try check(!CloudFavoritesCache.cacheSizeAllowed(baseLimit + contributed + 1, snapshot: budget))
        budget.records[21] = note(deleted: true)
        try check(CloudFavoritesCache.cacheSizeAllowed(baseLimit, snapshot: budget))
        try check(!CloudFavoritesCache.cacheSizeAllowed(baseLimit + 1, snapshot: budget))

        let cache = CloudFavoritesCache(account: "fixture-synced-note-search", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-synced-note-search-other", directory: folder)
        let first = try cache.apply(.init(key: "AQ==", more: false,
                                         changes: [old, note(id: 22, type: 4), note(id: 23, sequence: 0),
                                                   note(id: 24, projection: knownEmpty)]),
                                    against: cache.load())
        try check(first.missingMetadataIndexCount == 1 && first.missingTagIndexCount == 0)
        let targets = first.tagIndexTargets(excluding: [], includeNoteSearch: true)
        try check(targets == [Target(id: 21, sequence: 7)])
        try check(first.tagIndexTargets(excluding: [], includeCreation: true).isEmpty)
        let response = try decoder.decode(CloudFavoriteTagIndex.self, from: Data("""
        {"entries":[{"id":21,"sequence":7,"inspected":true,"tags":null,
        "noteSearch":{"rows":["研究计划 👩‍💻","第二行\\n补充\\t备忘"],"complete":false}}]}
        """.utf8))
        try check(response.matches(targets) && response.entries.first?.noteSearch == projection)
        let obsolete = try decoder.decode(CloudFavoriteTagIndex.self, from: Data("""
        {"entries":[{"id":21,"sequence":7,"inspected":true,"tags":null}]}
        """.utf8))
        try check(obsolete.matches(targets) && obsolete.entries.first?.noteSearch == nil)
        let pending = try cache.begin(.saveText("不写入正文搜索数据"))
        let before = try cache.load()
        do {
            _ = try other.applyTagIndex(response, targets: targets, against: before)
            preconditionFailure("Note projection is account-scoped")
        } catch CloudFavoritesCache.Issue.changed {}
        let enriched = try cache.applyTagIndex(response, targets: targets, against: before)
        try check(enriched.key == before.key && enriched.updated == before.updated && enriched.pending == pending)
        try check(enriched.records[21] == indexed && enriched.records[24]?.noteSearch == knownEmpty)
        try check(enriched.missingMetadataIndexCount == 0 && enriched.tagIndexTargets(excluding: [], includeNoteSearch: true).isEmpty)
        try check(cache.applyTagIndex(obsolete, targets: targets, against: enriched) == enriched)
        try check(cache.load() == enriched)

        let conflicting = Projection(rows: projection.rows, complete: true)
        let changed = CloudFavoriteTagIndex(entries: [
            .init(id: 21, sequence: 7, inspected: true, tags: nil, noteSearch: conflicting)
        ])
        do {
            _ = try cache.applyTagIndex(changed, targets: targets, against: enriched)
            preconditionFailure("Competing exact-version backfill must not overwrite known projection")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        for bad in [
            CloudFavoriteTagIndex.Entry(id: 21, sequence: 7, inspected: false, tags: nil, noteSearch: projection),
            .init(id: 21, sequence: 0, inspected: true, tags: nil, noteSearch: projection),
            .init(id: 21, sequence: 7, inspected: true, tags: nil,
                  noteSearch: .init(rows: [String(repeating: "a", count: 513)], complete: true))
        ] {
            try check(!bad.valid)
        }
        do {
            let badLiveType = CloudFavoriteTagIndex(entries: [
                .init(id: 22, sequence: 7, inspected: true, tags: nil, noteSearch: projection)
            ])
            _ = try cache.applyTagIndex(badLiveType, targets: [.init(id: 22, sequence: 7)], against: enriched)
            preconditionFailure("Non-note exact-version receipts cannot populate note text")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try cache.apply(.init(key: "Ag==", more: false, changes: [note(projection: conflicting)]), against: enriched)
            preconditionFailure("Competing exact-version delta must not overwrite known projection")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(cache.load() == enriched)
        let preserved = try cache.apply(.init(key: "Ag==", more: false, changes: [old]), against: enriched)
        try check(preserved.records[21]?.noteSearch == projection)
        let refreshed = try cache.apply(.init(key: "Aw==", more: false, changes: [note(sequence: 8)]), against: preserved)
        try check(refreshed.records[21]?.noteSearch == nil && refreshed.missingMetadataIndexCount == 1)
        do {
            _ = try cache.applyTagIndex(response, targets: targets, against: refreshed)
            preconditionFailure("A stale note projection cannot enrich a newer note")
        } catch CloudFavoritesCache.Issue.changed {}
        let erased = try cache.apply(.init(key: "BA==", more: false,
                                          changes: [note(sequence: 8, projection: projection)]), against: refreshed)
        let tombstone = try cache.apply(.init(key: "BQ==", more: false,
                                             changes: [note(sequence: 8, deleted: true)]), against: erased)
        try check(tombstone.records[21]?.deleted == true && tombstone.records[21]?.noteSearch == nil)
        try check(tombstone.tagIndexTargets(excluding: [], includeNoteSearch: true).isEmpty && cache.load() == tombstone)
    }

    private static func verifyNoteBodySearch() throws {
        typealias Search = CloudFavoriteNoteBodySearch
        let timestamp: UInt32 = 1_700_000_000
        let selectedTag = "自用"
        let day = Date(timeIntervalSince1970: Double(timestamp))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let range = CloudFavoriteDateRange(startDay: day, endDay: day, calendar: calendar)!
        let filter = CloudFavoriteSearchFilter(query: " 计划 ", types: [18, 4], exactTag: selectedTag, dateRange: range)
        func note(_ id: UInt32, seq: UInt32 = 7, type: Int32 = 18, date: UInt32? = timestamp,
                  tags: [String]? = [selectedTag], title: String = "主题", preview: String = "摘要",
                  deleted: Bool = false) -> CloudFavorite {
            .init(id: id, sequence: seq, type: type, updated: timestamp, deleted: deleted,
                  title: deleted ? "" : title, preview: deleted ? "" : preview,
                  tags: deleted ? nil : tags, tagIndexed: deleted || tags == nil ? nil : true,
                  createdAt: deleted || seq == 0 ? nil : date,
                  creationIndexed: deleted || seq == 0 || date == nil ? nil : true)
        }
        func body(_ id: UInt32, _ blocks: [[String: Any]], seq: UInt32 = 7) throws -> CloudFavoriteNoteBody {
            let data: [String: Any] = ["id": id, "sequence": seq, "blocks": blocks]
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        func run(_ text: String, address: String? = nil) -> [String: Any] {
            ["text": text, "address": address as Any? ?? NSNull()]
        }
        let text: [String: Any] = ["kind": "text", "text": "旅行计划清单"]
        let task: [String: Any] = ["kind": "todo", "text": "落实旅行计划", "checked": false]
        let url = "https://example.test/opaque-address-token"
        let linked: [String: Any] = ["kind": "linked_text", "runs": [run("计"), run("划", address: url)]]
        let nontext: [[String: Any]] = [
            ["kind": "image", "position": 1],
            ["kind": "video", "position": 2],
            ["kind": "attachment", "attachmentType": "file", "title": "旅行计划.pdf", "format": "pdf"],
            ["kind": "location", "location": ["latitude": 10, "longitude": 20, "name": "旅行计划", "address": "旅行计划"]],
            ["kind": "divider"]
        ]
        let records = (101...107).map { note(UInt32($0)) } + [
            note(108, seq: 0), note(109, type: 4), note(110, deleted: true), note(111, date: timestamp - 172_800),
            note(112, date: nil), note(113, tags: ["其他"]), note(114, tags: nil),
            note(115, title: "旅行计划"), note(116, tags: [selectedTag, "旅行计划"]), note(117, preview: "旅行计划")
        ]
        var search = Search(filter: filter, favorites: records)!
        try check(search.filter == filter && search.total == 7 && search.attempted == 0 && search.unread == 7)
        try check(search.next == .init(id: 101, sequence: 7) && search.matched.isEmpty)
        try check(!search.record(.init(id: 102, sequence: 7), body: body(102, [task])))
        try check(!search.record(.init(id: 101, sequence: 8), body: body(101, [text], seq: 8)))
        try check(search.attempted == 0 && search.unread == 7)
        try check(search.record(.init(id: 101, sequence: 7), body: body(101, [text])))
        try check(search.attempted == 1 && search.unread == 6 && search.matches(note(101)))
        try check(!search.record(.init(id: 101, sequence: 7), body: nil)) // replay does not erase a match
        try check(search.record(.init(id: 102, sequence: 7), body: body(102, [task])))
        try check(search.record(.init(id: 103, sequence: 7), body: body(103, [linked])))
        try check(search.record(.init(id: 104, sequence: 7), body: body(999, [text])))
        try check(search.record(.init(id: 105, sequence: 7), body: body(105, [text], seq: 8)))
        try check(search.record(.init(id: 106, sequence: 7), body: nil))
        try check(search.record(.init(id: 107, sequence: 7), body: body(107, nontext)))
        try check(search.next == nil && search.attempted == 7 && search.unread == 3)
        try check(search.matched == Set([note(101), note(102), note(103)].map(Search.Target.init)))
        for changed in [note(101, seq: 8), note(101, deleted: true), note(101, date: nil),
                        note(101, tags: ["其他"]), note(101, type: 4)] {
            try check(!search.matches(changed))
        }
        try check(filter.matches(note(115, title: "旅行计划")) && !search.matches(note(115, title: "旅行计划")))

        let addressFilter = CloudFavoriteSearchFilter(query: "opaque-address-token", types: [], exactTag: nil, dateRange: nil)
        var addressSearch = Search(filter: addressFilter, favorites: [note(101)])!
        try check(addressSearch.record(.init(id: 101, sequence: 7), body: body(101, [linked])))
        try check(addressSearch.unread == 0 && addressSearch.matched.isEmpty)
        let unversioned = Search(filter: addressFilter, favorites: [note(108, seq: 0)])!
        try check(unversioned.total == 1 && unversioned.attempted == 0 && unversioned.unread == 1 && unversioned.next == nil)
        var malformed = Search(filter: filter, favorites: [note(101)])!
        try check(malformed.record(.init(id: 101, sequence: 7), body: body(101, [])))
        try check(malformed.unread == 1 && malformed.matched.isEmpty)
        try check(Search(filter: filter, favorites: [note(101), note(101, seq: 8)]) == nil)
        try check(Search(filter: filter, favorites: Array(repeating: note(101), count: Search.maximumInventory + 1)) == nil)
        try check(Search(filter: filter, favorites: [note(109, type: 4)])?.total == 0)
        let missingQuery = CloudFavoriteSearchFilter(query: " \n ", types: [], exactTag: nil, dateRange: nil)
        try check(Search(filter: missingQuery, favorites: [note(101)]) == nil)
        let longQuery = CloudFavoriteSearchFilter(query: String(repeating: "计", count: 86), types: [], exactTag: nil,
                                                  dateRange: nil)
        try check(Search(filter: longQuery, favorites: [note(101)]) == nil)
        try check(Search.admits(note(101), filter: filter) && !Search.admits(note(112, date: nil), filter: filter))
    }

    private static func verifyFavoriteDateSearch(_ folder: URL) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let march = calendar.date(from: .init(year: 2024, month: 3, day: 10, hour: 12))!
        let sameDay = CloudFavoriteDateRange(startDay: march, endDay: march, calendar: calendar)!
        let start = UInt32(sameDay.start!.timeIntervalSince1970)
        let end = UInt32(sameDay.endExclusive!.timeIntervalSince1970)
        try check(end - start == 23 * 3_600)
        try check(!sameDay.contains(start - 1) && sameDay.contains(start) && sameDay.contains(end - 1) && !sameDay.contains(end))
        let november = calendar.date(from: .init(year: 2024, month: 11, day: 3, hour: 12))!
        let fallDay = CloudFavoriteDateRange(startDay: november, endDay: november, calendar: calendar)!
        try check(fallDay.endExclusive!.timeIntervalSince(fallDay.start!) == 25 * 3_600)
        try check(CloudFavoriteDateRange(startDay: november, endDay: march, calendar: calendar) == nil)
        try check(CloudFavoriteDateRange(startDay: nil, endDay: nil, calendar: calendar) == nil)
        let throughDay = CloudFavoriteDateRange(startDay: nil, endDay: march, calendar: calendar)!
        let fromDay = CloudFavoriteDateRange(startDay: march, endDay: nil, calendar: calendar)!
        try check(throughDay.contains(start - 10) && !throughDay.contains(end))
        try check(fromDay.contains(end) && !fromDay.contains(start - 1) && !fromDay.contains(0) && !fromDay.contains(nil))
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcDay = CloudFavoriteDateRange(startDay: march, endDay: march, calendar: utc)!
        try check(sameDay.contains(end - 1) && !utcDay.contains(end - 1))

        let clip = CloudFavorite(id: 1, sequence: 3, type: 4, updated: end, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true, createdAt: start, creationIndexed: true)
        let shortClip = CloudFavorite(id: 2, sequence: 5, type: 16, updated: end - 1, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true,
            creationIndexed: true, dateFallsBackToUpdate: true)
        let legacy = CloudFavorite(id: 3, sequence: 5, type: 4, updated: start, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true)
        let unknown = CloudFavorite(id: 4, sequence: 5, type: 4, updated: start, deleted: false,
            title: "Road trip", preview: "clip", tags: ["work"], tagIndexed: true, creationIndexed: true)
        let picture = CloudFavorite(id: 5, sequence: 5, type: 2, updated: start, deleted: false,
            title: "Road trip", preview: "", tags: ["work"], tagIndexed: true, createdAt: start, creationIndexed: true)
        let filter = CloudFavoriteSearchFilter(query: " road ", types: [4, 16], exactTag: "work", dateRange: sameDay)
        try check(filter.isFiltering && filter.searchesTags)
        try check([clip, shortClip, legacy, unknown, picture].filter(filter.matches).map(\.id) == [1, 2])
        try check([clip, shortClip, legacy, unknown, picture].filter(filter.hasUnknownDate).map(\.id) == [3, 4])
        try check(clip.favoriteDate == start && shortClip.favoriteDate == end - 1 && legacy.favoriteDate == nil)
        let all = CloudFavoriteSearchFilter(query: "", types: [], exactTag: nil, dateRange: nil)
        try check(!all.isFiltering && all.matches(legacy) && all.matches(unknown))
        try check(!all.matches(item(id: 6, seq: 1, deleted: true)))
        let noTag = CloudFavoriteSearchFilter(query: "road", types: [4], exactTag: "missing", dateRange: sameDay)
        try check(noTag.matchesScope(clip) && !noTag.matches(clip))

        let cache = CloudFavoritesCache(account: "fixture-favorite-date-index", directory: folder)
        let first = try cache.apply(.init(key: "AQ==", more: false, changes: [legacy, unknown, picture]), against: cache.load())
        try check(first.missingTagIndexCount == 0 && first.missingMetadataIndexCount == 1)
        let targets = first.tagIndexTargets(excluding: [], includeCreation: true)
        try check(targets == [.init(id: 3, sequence: 5)])
        func index(_ json: String) throws -> CloudFavoriteTagIndex {
            try JSONDecoder().decode(CloudFavoriteTagIndex.self, from: Data(json.utf8))
        }
        let received = try index("""
        {"entries":[{"id":3,"sequence":5,"inspected":true,"tags":null,"creationIndexed":true,"createdAt":\(start)}]}
        """)
        let indexed = try cache.applyTagIndex(received, targets: targets, against: first)
        try check(indexed.records[3]?.favoriteDate == start && indexed.records[3]?.tags == ["work"])
        try check(indexed.key == first.key && indexed.updated == first.updated && indexed.missingMetadataIndexCount == 0)
        let resumed = try cache.apply(.init(key: "Ag==", more: false, changes: [legacy]), against: indexed)
        try check(resumed.records[3]?.favoriteDate == start)
        var bad = legacy
        bad.createdAt = start + 1
        bad.creationIndexed = true
        do {
            _ = try cache.apply(.init(key: "Aw==", more: false, changes: [bad]), against: resumed)
            preconditionFailure("same Favorite version cannot have a different verified creation timestamp")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        for fields in ["\"createdAt\":0,\"creationIndexed\":true",
                       "\"createdAt\":12,\"creationIndexed\":null",
                       "\"dateFallsBackToUpdate\":true,\"createdAt\":12,\"creationIndexed\":true"] {
            let invalid = try index("""
            {"entries":[{"id":3,"sequence":5,"inspected":true,\(fields)}]}
            """)
            try check(!invalid.matches(targets))
        }
        let notInspected = try index("""
        {"entries":[{"id":3,"sequence":5,"inspected":false,"creationIndexed":true,"dateFallsBackToUpdate":true}]}
        """)
        try check(!notInspected.matches(targets))
        try check(cache.load() == resumed)
    }

    private static func verifyDurableContinuation(_ folder: URL) throws {
        let directory = folder.appendingPathComponent("cursor-trail", isDirectory: true)
        let mine = CloudFavoritesCache(account: "fixture-page-chain", directory: directory)
        let other = CloudFavoritesCache(account: "fixture-page-other", directory: directory)
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        var snapshot = try mine.load()
        var knownTags = item(id: 4, seq: 1)
        knownTags.tags = []
        knownTags.tagIndexed = true
        var unknownTags = item(id: 8, seq: 1)
        unknownTags.tagIndexed = true
        for index in UInt8(1)...UInt8(13) {
            let row: CloudFavorite
            switch index {
            case 4: row = knownTags
            case 8: row = unknownTags
            case 11: row = .init(id: 11, sequence: 0, type: 2, updated: 1,
                                 deleted: false, title: "", preview: "image")
            case 12: row = item(id: 12, seq: 1, deleted: true)
            default: row = item(id: UInt32(index), seq: 1)
            }
            snapshot = try mine.apply(.init(key: key(index), more: true, changes: [row]), against: snapshot)
        }
        try check(snapshot.more && snapshot.favorites.count == 12)
        try check(snapshot.continuationDigests?.count == 14)
        try check(snapshot.unknownTagCount(for: nil) == 11 && snapshot.unknownTagCount(for: 2) == 1)
        try check(snapshot.unknownTagCount(for: 1) == 10 && snapshot.unknownTagCount(for: 18) == 0)
        let reopened = CloudFavoritesCache(account: mine.account, directory: directory)
        try check(reopened.load() == snapshot)
        try check(other.load().continuationDigests == nil)
        for more in [true, false] {
            do {
                _ = try reopened.apply(.init(key: key(2), more: more, changes: [item(id: 52, seq: 1)]), against: snapshot)
                preconditionFailure("a cursor must not return to an older page after reopening")
            } catch CloudFavoritesCache.Issue.cursorLoop {}
        }
        try check(reopened.load() == snapshot)
        let terminal = try reopened.apply(.init(key: key(13), more: false, changes: []), against: snapshot)
        try check(terminal.continuationDigests == nil && !terminal.more && terminal.records == snapshot.records)
        let laterPass = try reopened.apply(.init(key: key(2), more: true, changes: []), against: terminal)
        try check(laterPass.continuationDigests?.count == 2)

        // Older caches only stored the last checkpoint. Resume that
        // cursor without reissuing a request for the start of the list.
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        let file = files[0]
        var legacy = laterPass
        legacy.continuationDigests = nil
        try JSONEncoder().encode(legacy).write(to: file)
        let base = try reopened.load()
        try check(base.key == key(2) && base.more && base.continuationDigests == nil)
        let migrated = try reopened.apply(.init(key: key(3), more: true, changes: []), against: base)
        try check(migrated.continuationDigests?.count == 2)
        do {
            _ = try reopened.apply(.init(key: key(2), more: true, changes: []), against: migrated)
            preconditionFailure("a newly migrated trail must still detect cycles")
        } catch CloudFavoritesCache.Issue.cursorLoop {}

        // Construct the upper-bound snapshot directly for a cheap fixture.
        var capped = migrated
        capped.continuationDigests = (0..<12_000).map { String(format: "%064x", $0) } + [migrated.continuationDigests!.last!]
        try JSONEncoder().encode(capped).write(to: file)
        try check(reopened.load() == capped)
        do {
            _ = try reopened.apply(.init(key: key(4), more: true, changes: []), against: capped)
            preconditionFailure("do not drop visited cursors to continue")
        } catch CloudFavoritesCache.Issue.continuationLimit {}
        try check(reopened.load() == capped)
        try check(reopened.apply(.init(key: key(4), more: false, changes: []), against: capped).continuationDigests == nil)
        capped.continuationDigests = Array(repeating: migrated.continuationDigests!.last!, count: 2)
        try JSONEncoder().encode(capped).write(to: file)
        do { _ = try reopened.load(); preconditionFailure("duplicate cursor digest persisted") }
        catch CloudFavoritesCache.Issue.damaged {}
    }

    private static func verifySingleFavoriteDeleteConfirmation(_ folder: URL) throws {
        let id: UInt32 = 341
        let reviewed: UInt32 = 7
        let account = "fixture-single-delete-confirmation"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: account + "-other", directory: folder)
        let command = CloudFavoriteCommand.delete(id: id, sequence: reviewed)
        func row(_ sequence: UInt32, id otherID: UInt32? = nil, deleted: Bool = true, marked: Bool? = true,
                 type: Int32 = 1, updated: UInt32 = 1) -> CloudFavorite {
            .init(id: otherID ?? id, sequence: sequence, type: type, updated: updated,
                  deleted: deleted, title: "", preview: deleted ? "" : "hello", syncDeletion: marked)
        }
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        let original = row(reviewed, deleted: false, marked: nil)
        _ = try cache.apply(.init(key: key(1), more: false, changes: [original]), against: cache.load())
        do {
            _ = try cache.begin(.delete(id: id, sequence: UInt32.max))
            preconditionFailure("A fresh deletion cannot promise a nonexistent higher version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(cache.load().pending == nil)
        let historicalMaximum = try JSONDecoder().decode(CloudFavoritesCache.Review.self, from: JSONEncoder().encode(
            CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: UInt32.max)))
        try check(historicalMaximum.valid && historicalMaximum.expectedDeleteSequence == UInt32.max)
        let attempt = try cache.begin(command)
        try check(attempt.target == id && attempt.expectedDeleteSequence == reviewed &&
                  attempt.singleDeleteTarget == .init(id: id, sequence: reviewed) && attempt.deleteAcknowledged == nil)
        try check(command.payload(operation: attempt.operation)["sequence"] as? UInt32 == reviewed)
        try check(!row(0).valid && !row(reviewed, deleted: false).valid && !row(reviewed, marked: false).valid)
        for invalid in [
            CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: 0),
            .init(operation: UUID(), kind: "delete", target: id, deleteAcknowledged: true),
            .init(operation: UUID(), kind: "delete", target: id, expectedDeleteSequence: reviewed, deleteAcknowledged: false),
            .init(operation: UUID(), kind: "tags", target: id, expectedDeleteSequence: reviewed),
            .init(operation: UUID(), kind: "delete", target: id, acknowledgedID: id, expectedDeleteSequence: reviewed)
        ] {
            try check(!invalid.valid && invalid.singleDeleteTarget == nil)
        }
        let ack = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data("{\"outcome\":\"accepted\",\"id\":\(id)}".utf8))
        do {
            try cache.finish(attempt, receipt: ack)
            preconditionFailure("A single RPC acknowledgement must not resolve deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            try cache.finish(attempt)
            preconditionFailure("A receipt-free clear must not resolve a modern single deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        let rawExtra = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data(
            "{\"outcome\":\"accepted\",\"id\":\(id),\"noteSaveIssue\":null}".utf8))
        let unknownExtra = try JSONDecoder().decode(CloudFavoriteReceipt.self, from: Data(
            "{\"outcome\":\"accepted\",\"id\":\(id),\"unverifiedExtra\":true}".utf8))
        for invalid in [
            CloudFavoriteReceipt(outcome: .needsReview, id: id), .init(outcome: .accepted, id: id + 1),
            .init(outcome: .accepted, id: nil), .init(outcome: .accepted, id: 0),
            .init(outcome: .accepted, id: id, deleteResults: []), .init(outcome: .accepted, id: id, tagResults: []),
            .init(outcome: .accepted, id: id, inlineSaveIssue: .readbackUnconfirmed), rawExtra, unknownExtra
        ] {
            do {
                try cache.recordSingleDeleteAcknowledgement(attempt, receipt: invalid)
                preconditionFailure("Extra or incorrect data must not stamp an acknowledgement")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            try check(cache.load().pending == attempt)
        }
        let otherAttempt = try other.begin(command)
        do {
            try other.recordSingleDeleteAcknowledgement(attempt, receipt: ack)
            preconditionFailure("Wrong account's pending deletion must not change")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(other.load().pending == otherAttempt)
        var wrongVersion = attempt
        wrongVersion.expectedDeleteSequence = reviewed + 1
        do {
            try cache.recordSingleDeleteAcknowledgement(wrongVersion, receipt: ack)
            preconditionFailure("ID alone is not the proof for a reviewed operation")
        } catch CloudFavoritesCache.Issue.changed {}

        try cache.recordSingleDeleteAcknowledgement(attempt, receipt: ack)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        var before = try reopened.load()
        let stamped = before.pending!
        try check(stamped.operation == attempt.operation && stamped.deleteAcknowledged == true &&
                  stamped.acknowledgedSaveID == nil && before.records[id] == original)
        try reopened.recordSingleDeleteAcknowledgement(stamped, receipt: ack) // already durable
        do {
            _ = try reopened.begin(.saveText("不可越过待确认删除"))
            preconditionFailure("The ack does not enable a second write")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        do {
            try reopened.finish(stamped, receipt: .init(outcome: .notSubmitted, id: nil))
            preconditionFailure("A conflicting later result cannot undo an acknowledgement")
        } catch CloudFavoritesCache.Issue.invalidPage {}

        let notEnough: [[CloudFavorite]] = [
            [row(99, id: 342)], [row(6)], [row(7)], [row(9, deleted: false, marked: nil)],
            [row(8)], [row(11, marked: nil, type: 8, updated: 40)]
        ]
        for (index, changes) in notEnough.enumerated() {
            before = try reopened.apply(.init(key: key(UInt8(index + 2)), more: false, changes: changes), against: before)
            try check(before.pending == stamped)
        }
        let restarted = CloudFavoritesCache(account: account, directory: folder)
        try check(restarted.load() == before && before.records[id]?.sequence == 11 && before.records[id]?.syncDeletion == nil)
        let empty = try restarted.apply(.init(key: before.key, more: false, changes: []), against: before)
        try check(empty.pending == stamped)
        let explicit = row(11, type: 0, updated: 30)
        do {
            _ = try restarted.apply(.init(key: key(8), more: false, changes: [explicit, explicit]), against: empty)
            preconditionFailure("A rejected page cannot confirm deletion")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(restarted.load() == empty)
        let verified = try restarted.apply(.init(key: key(8), more: false, changes: [explicit]), against: empty)
        try check(verified.pending == nil && verified.records[id] == explicit && restarted.load() == verified)

        // A previously cached marker may survive a same-version detail
        // projection, but only incoming Cmd200 proof can confirm.
        let later = try restarted.begin(.delete(id: id, sequence: 10))
        let cached = try restarted.load()
        let cachedOnly = try restarted.apply(.init(key: cached.key, more: false, changes: []), against: cached)
        try check(cachedOnly.pending == later)
        do {
            _ = try restarted.apply(.init(key: key(9), more: false, changes: [row(11, type: 8, updated: 40)]), against: cachedOnly)
            preconditionFailure("A conflicting sync event must not overwrite prior sync proof at the same version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(restarted.load() == cachedOnly)
        let unmarked = try restarted.apply(.init(key: key(9), more: false,
            changes: [row(11, marked: nil, type: 0, updated: 30)]), against: cachedOnly)
        try check(unmarked.pending == later && unmarked.records[id]?.syncDeletion == true)
        try restarted.acknowledgeUncertainty(later)
        try check(restarted.load().pending == nil)

        let pendingUnknown = try other.load()
        let goalReached = try other.apply(.init(key: key(1), more: false, changes: [row(8)]), against: pendingUnknown)
        try check(otherAttempt.deleteAcknowledged == nil && goalReached.pending == nil)
        let tags = try other.begin(.tags(id: id, sequence: 8, values: ["保留挂起"]))
        let withTags = try other.apply(.init(key: key(2), more: false, changes: [row(9)]), against: other.load())
        try check(withTags.pending == tags)

        // A pre-upgrade format-1 journal has no reviewed delete sequence.
        let legacyDirectory = folder.appendingPathComponent("legacy-single-delete", isDirectory: true)
        let legacyCache = CloudFavoritesCache(account: account + "-legacy", directory: legacyDirectory)
        var old = try legacyCache.apply(.init(key: key(1), more: false, changes: [original]), against: legacyCache.load())
        let oldReview = CloudFavoritesCache.Review(operation: UUID(), kind: "delete", target: id)
        old.pending = oldReview
        let files = try FileManager.default.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        try JSONEncoder().encode(old).write(to: files[0], options: .atomic)
        let legacy = try legacyCache.load()
        try check(legacy.pending?.valid == true && legacy.pending?.singleDeleteTarget == nil)
        do {
            try legacyCache.recordSingleDeleteAcknowledgement(oldReview, receipt: ack)
            preconditionFailure("A legacy pending deletion cannot be stamped without a version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let legacyTombstone = try legacyCache.apply(.init(key: key(2), more: false, changes: [row(8)]), against: legacy)
        try check(legacyTombstone.pending == oldReview)
        try legacyCache.acknowledgeUncertainty(oldReview)
        try check(legacyCache.load().pending == nil)
    }

    private static func verifySingleFavoriteEditReadbackJournal(_ folder: URL) throws {
        let target: UInt32 = 311
        let sequence: UInt32 = 19
        let edits: [CloudFavoriteCommand] = [
            .tags(id: target, sequence: sequence, values: ["已复核标签"]),
            .editText(id: target, sequence: sequence, text: "已复核文字"),
            .editLink(id: target, sequence: sequence, title: "已复核网页", address: "https://example.invalid/reviewed")
        ]
        let original = item(id: target, seq: sequence, note: "上一次已同步的摘要")
        let decoder = JSONDecoder()
        let unverified = try decoder.decode(CloudFavoriteReceipt.self, from: Data("""
        {"outcome":"needs_review","id":\(target)}
        """.utf8))
        let confirmed = try decoder.decode(CloudFavoriteReceipt.self, from: Data("""
        {"outcome":"accepted","id":\(target)}
        """.utf8))
        for command in edits {
            let account = "fixture-single-write-\(command.kind)"
            let cache = CloudFavoritesCache(account: account, directory: folder)
            let other = CloudFavoritesCache(account: account + "-other", directory: folder)
            _ = try cache.apply(.init(key: "AQ==", more: false, changes: [original]), against: cache.load())
            let attempt = try cache.begin(command)
            let payload = command.payload(operation: attempt.operation)
            try check(payload["kind"] as? String == command.kind && attempt.kind == command.kind &&
                      payload["sequence"] as? UInt32 == sequence && payload["id"] as? UInt32 == target &&
                      command.binaryMedia == nil && attempt.target == target && !attempt.isInlineSave && attempt.acknowledgedSaveID == nil)

            // A post-ack readback miss may include the exact existing ID;
            // neither that ID nor a transport-unknown receipt is success.
            for receipt in [unverified, .init(outcome: .needsReview, id: nil)] {
                do {
                    try cache.finish(attempt, receipt: receipt)
                    preconditionFailure("Unverified single edit may not resolve the journal")
                } catch CloudFavoritesCache.Issue.changed {}
                try check(cache.load().pending == attempt)
                try check(cache.recordInlineSaveAcknowledgement(attempt, receipt: receipt) == nil)
            }
            do {
                try cache.retainAcknowledgedSaveID(attempt, id: target)
                preconditionFailure("An existing target is never a newly returned save ID")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            let reopened = CloudFavoritesCache(account: account, directory: folder)
            let beforeSync = try reopened.load()
            try check(beforeSync.pending == attempt && beforeSync.pending?.acknowledgedSaveID == nil)
            try check(beforeSync.records[target] == original)
            let whilePending = try reopened.apply(.init(key: "AQ==", more: false, changes: []), against: beforeSync)
            try check(whilePending.pending == attempt && whilePending.records[target] == original)
            do {
                _ = try reopened.begin(.saveText("试图写入另一项"))
                preconditionFailure("No second write is permitted while readback is pending")
            } catch CloudFavoritesCache.Issue.pendingWrite {}

            for wrongID: UInt32? in [nil, 0, target + 1] {
                do {
                    try reopened.finish(attempt, receipt: .init(outcome: .accepted, id: wrongID))
                    preconditionFailure("Wrong verification target may not resolve a single edit")
                } catch CloudFavoritesCache.Issue.invalidPage {}
            }
            let otherAttempt = try other.begin(command)
            do {
                try other.finish(attempt, receipt: confirmed)
                preconditionFailure("The same item number is not proof for another account")
            } catch CloudFavoritesCache.Issue.changed {}
            try check(other.load().pending == otherAttempt)
            let wrongKind = CloudFavoritesCache.Review(operation: attempt.operation,
                kind: command.kind == "tags" ? "edit_text" : "tags", target: target)
            let staleOperation = CloudFavoritesCache.Review(operation: UUID(), kind: command.kind, target: target)
            for wrongReview in [wrongKind, staleOperation] {
                do {
                    try reopened.finish(wrongReview, receipt: confirmed)
                    preconditionFailure("Another command or operation cannot use this verified ID")
                } catch CloudFavoritesCache.Issue.changed {}
                do {
                    try reopened.acknowledgeUncertainty(wrongReview)
                    preconditionFailure("Manual resolution is also exact to the saved operation")
                } catch CloudFavoritesCache.Issue.changed {}
            }
            try check(reopened.load() == whilePending)

            // Cover both deliberate recovery paths; neither optimistically
            // changes the inventory or synthesizes a new Favorite ID.
            if command.kind == "edit_text" {
                try reopened.acknowledgeUncertainty(attempt)
            } else {
                try reopened.finish(attempt, receipt: confirmed)
            }
            let after = try reopened.load()
            try check(after.pending == nil && after.key == whilePending.key && after.records == whilePending.records &&
                      after.noteEditWatermarks == whilePending.noteEditWatermarks)
        }
    }

    private static func verifyInlineFavoriteSaveDiagnostics(_ folder: URL) throws {
        typealias Stage = CloudFavoriteInlineSaveIssue
        let text = "save_text"
        let link = "save_link"
        let decoder = JSONDecoder()
        func receipt(_ stage: Any?, outcome: String, id: UInt32? = nil,
                     extra: [String: Any] = [:]) throws -> CloudFavoriteReceipt {
            var fields = extra
            fields["outcome"] = outcome
            fields["id"] = id
            fields["inlineSaveIssue"] = stage
            return try decoder.decode(CloudFavoriteReceipt.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let valid: [(Stage, String, UInt32?)] = [
            (.registrationRefused, "rejected", nil),
            (.registrationResourcesRefused, "rejected", nil),
            (.registrationUnconfirmed, "needs_review", nil),
            (.readbackUnconfirmed, "needs_review", 403)
        ]
        for (stage, outcome, id) in valid {
            let proof = try receipt(stage.rawValue, outcome: outcome, id: id)
            try check(proof.inlineSaveIssue == stage)
            try check(proof.admittedInlineSaveIssue(for: text) == stage && proof.admittedInlineSaveIssue(for: link) == stage)
            try check(proof.retainableInlineSaveAcknowledgement(for: text) == id)
            for wrongRoute in ["save_note", "save_mixed_note", "save_chat_visual", "edit_link", "delete_batch", "save_Link"] {
                try check(proof.admittedInlineSaveIssue(for: wrongRoute) == nil)
                try check(proof.retainableInlineSaveAcknowledgement(for: wrongRoute) == nil)
            }
            for wrongOutcome in ["accepted", "rejected", "not_submitted", "needs_review"].filter({ $0 != outcome }) {
                try check(receipt(stage.rawValue, outcome: wrongOutcome, id: id).admittedInlineSaveIssue(for: text) == nil)
            }
            for wrongID: UInt32? in id == nil ? [0, 99] : [nil, 0] {
                let mismatch = try receipt(stage.rawValue, outcome: outcome, id: wrongID)
                try check(mismatch.admittedInlineSaveIssue(for: text) == nil)
                try check(mismatch.retainableInlineSaveAcknowledgement(for: text) == nil)
            }
        }
        let proven = try receipt("readback_unconfirmed", outcome: "needs_review", id: 403)
        let legacy = try receipt(nil, outcome: "needs_review", id: 403)
        try check(legacy.admittedInlineSaveIssue(for: text) == nil && legacy.retainableInlineSaveAcknowledgement(for: link) == 403)
        for invalid: Any in ["unrecognized", 42, ["raw": "private"], NSNull()] {
            let malformed = try receipt(invalid, outcome: "needs_review", id: 403)
            try check(malformed.outcome == .needsReview && malformed.admittedInlineSaveIssue(for: text) == nil)
            try check(malformed.retainableInlineSaveAcknowledgement(for: text) == nil)
        }
        for extra: [String: Any] in [
            ["tagResults": []], ["deleteResults": []], ["noteSaveIssue": "readback_unconfirmed"],
            ["noteSaveIssue": ["unsupported": "do not expose"]]
        ] {
            let conflicting = try receipt("readback_unconfirmed", outcome: "needs_review", id: 403, extra: extra)
            try check(conflicting.admittedInlineSaveIssue(for: link) == nil)
            try check(conflicting.retainableInlineSaveAcknowledgement(for: link) == nil)
            try check(receipt(nil, outcome: "needs_review", id: 403, extra: extra)
                .retainableInlineSaveAcknowledgement(for: link) == nil)
        }

        let account = "fixture-inline-favorite-ack"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-inline-favorite-ack-other", directory: folder)
        let pending = try cache.begin(.saveText("fixture"))
        let wrongLeaseOperation = CloudFavoritesCache.Review(operation: UUID(), kind: text, target: nil)
        try check(cache.recordInlineSaveAcknowledgement(pending,
            receipt: receipt("registration_unconfirmed", outcome: "needs_review", id: 403)) == nil)
        try check(cache.load().pending == pending && cache.load().pending?.acknowledgedSaveID == nil)
        do {
            _ = try cache.recordInlineSaveAcknowledgement(wrongLeaseOperation, receipt: proven)
            preconditionFailure("Receipt for a different operation must not become a durable acknowledgement")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try other.recordInlineSaveAcknowledgement(pending, receipt: proven)
            preconditionFailure("Acknowledgements cannot cross account journals")
        } catch CloudFavoritesCache.Issue.changed {}
        var forged = pending
        forged.acknowledgedID = 403
        do {
            _ = try cache.recordInlineSaveAcknowledgement(forged, receipt: proven)
            preconditionFailure("A caller's claimed persisted ID is not proof")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(cache.recordInlineSaveAcknowledgement(pending, receipt: proven) == 403)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let stamped = try reopened.load().pending!
        try check(stamped.operation == pending.operation && stamped.kind == text && stamped.acknowledgedSaveID == 403)
        try check(reopened.recordInlineSaveAcknowledgement(stamped, receipt: proven) == 403)
        do {
            _ = try reopened.recordInlineSaveAcknowledgement(stamped,
                receipt: receipt("readback_unconfirmed", outcome: "needs_review", id: 404))
            preconditionFailure("A conflicting acknowledgement must not replace the exact ID")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            _ = try reopened.begin(.saveText("must not replay"))
            preconditionFailure("Even exact acknowledged IDs do not unlock a second save")
        } catch CloudFavoritesCache.Issue.pendingWrite {}
        do {
            try reopened.finish(stamped, receipt: .init(outcome: .accepted, id: 404))
            preconditionFailure("Acknowledge only confirms availability of a scoped ID, not success or any other ID")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(reopened.load().pending == stamped)
        try reopened.acknowledgeUncertainty(stamped)

        let newer = try reopened.begin(.saveLink(title: "fixture", address: "https://example.test/"))
        do {
            _ = try reopened.recordInlineSaveAcknowledgement(pending, receipt: proven)
            preconditionFailure("An old save acknowledgement cannot be reused by another pending operation")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(reopened.recordInlineSaveAcknowledgement(newer, receipt: legacy) == 403)
        let latest = try reopened.load().pending!
        try check(latest.operation == newer.operation && latest.kind == link && latest.acknowledgedSaveID == 403)
    }

    private static func verifyNoteSaveDiagnostics(_ folder: URL) throws {
        typealias Stage = CloudFavoriteNoteSaveIssue
        let mixed = "save_mixed_note"
        let plain = "save_note"
        let decoder = JSONDecoder()
        func receipt(_ stage: Any?, outcome: String, id: UInt32? = nil,
                     extra: [String: Any] = [:]) throws -> CloudFavoriteReceipt {
            var fields = extra
            fields["outcome"] = outcome
            fields["id"] = id
            fields["noteSaveIssue"] = stage
            return try decoder.decode(CloudFavoriteReceipt.self, from: JSONSerialization.data(withJSONObject: fields))
        }

        for stage: Stage in [.invalidNote, .uploadRouteUnavailable, .videoRouteUnavailable, .locationNotVerified,
                             .mediaUploadFailed, .bodyUploadFailed] {
            let result = try receipt(stage.rawValue, outcome: "not_submitted")
            try check(result.admittedNoteSaveIssue(for: mixed) == stage)
            try check(result.retainableNoteSaveAcknowledgement(for: mixed) == nil)
            let mixedOnly = [Stage.videoRouteUnavailable, .locationNotVerified, .mediaUploadFailed].contains(stage)
            try check(result.admittedNoteSaveIssue(for: plain) == (mixedOnly ? nil : stage))
        }
        for stage: Stage in [.locationNotVerified, .mediaUploadFailed, .bodyUploadFailed, .registrationNotSent,
                             .registrationRefused, .registrationResourcesRefused, .registrationUnconfirmed] {
            let result = try receipt(stage.rawValue, outcome: "needs_review")
            try check(result.admittedNoteSaveIssue(for: mixed) == stage)
            try check(result.retainableNoteSaveAcknowledgement(for: mixed) == nil)
            try check(receipt(stage.rawValue, outcome: "accepted", id: 1).admittedNoteSaveIssue(for: mixed) == nil)
            try check(receipt(stage.rawValue, outcome: "needs_review", id: 1)
                .retainableNoteSaveAcknowledgement(for: mixed) == nil)
        }
        try check(receipt("registration_resources_refused", outcome: "rejected").admittedNoteSaveIssue(for: mixed) == nil)
        try check(receipt("registration_refused", outcome: "not_submitted").admittedNoteSaveIssue(for: plain) == nil)
        try check(receipt("upload_route_unavailable", outcome: "needs_review").admittedNoteSaveIssue(for: plain) == nil)
        let verified = try receipt("readback_unconfirmed", outcome: "needs_review", id: 802)
        try check(verified.admittedNoteSaveIssue(for: plain) == .readbackUnconfirmed)
        try check(verified.admittedNoteSaveIssue(for: mixed) == .readbackUnconfirmed)
        for kind in ["save_text", "save_link", "delete_batch", "edit_note_blocks"] {
            try check(verified.admittedNoteSaveIssue(for: kind) == nil)
            try check(verified.retainableNoteSaveAcknowledgement(for: kind) == nil)
        }
        for id: UInt32? in [nil, 0] {
            try check(receipt("readback_unconfirmed", outcome: "needs_review", id: id)
                .admittedNoteSaveIssue(for: mixed) == nil)
        }
        try check(receipt("readback_unconfirmed", outcome: "needs_review", id: 802, extra: ["tagResults": []])
            .retainableNoteSaveAcknowledgement(for: mixed) == nil)
        for stage: Any in ["unknown_native_status", 42, ["note": "untrusted"]] {
            let result = try receipt(stage, outcome: "needs_review", id: 802)
            try check(result.outcome == .needsReview && result.admittedNoteSaveIssue(for: plain) == nil)
            try check(result.retainableNoteSaveAcknowledgement(for: plain) == nil)
        }
        let legacy = try receipt(nil, outcome: "needs_review", id: 802)
        try check(legacy.admittedNoteSaveIssue(for: plain) == nil)
        try check(legacy.retainableNoteSaveAcknowledgement(for: plain) == 802)

        let account = "fixture-note-save-diagnostics"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let note = CloudFavoriteTextNote(account: account, draftID: UUID(), revision: UUID(),
                                         title: "", paragraphs: ["fixture"])!
        let pending = try cache.begin(.saveNote(note))
        try check(pending.acknowledgedSaveID == nil)
        try cache.retainAcknowledgedSaveID(pending, id: verified.retainableNoteSaveAcknowledgement(for: plain)!)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let retained = try reopened.load().pending!
        try check(retained.operation == pending.operation && retained.acknowledgedSaveID == 802)
        try check(reopened.load().noteStatus(note.draftID) == .pending)
        let other = CloudFavoritesCache(account: "fixture-note-save-diagnostics-other", directory: folder)
        try check(other.load().pending?.acknowledgedSaveID == nil)
        do { _ = try reopened.begin(.saveNote(note)); preconditionFailure("Scoped lookup must not unlock an upload") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try reopened.retainAcknowledgedSaveID(pending, id: 803); preconditionFailure("Stale acknowledgement replaced") }
        catch CloudFavoritesCache.Issue.changed {}
    }

    private static func verifyNoteBlockStructure(_ folder: URL) throws {
        typealias Edit = CloudFavoriteNoteBlockEdit
        let account = "fixture-note-structure"
        let revision = String(repeating: "bc", count: 32)
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let text: (String) -> [String: Any] = { ["kind": "text", "text": $0] }
        let todo: [String: Any] = ["kind": "todo", "text": "Retained", "checked": true]
        let image: [String: Any] = ["kind": "image", "position": 1]
        let divider: [String: Any] = ["kind": "divider"]
        let link: [String: Any] = ["kind": "linked_text", "runs": [["text": "Keep", "address": "https://example.invalid/"]]]
        func body(_ blocks: [[String: Any]], kinds: [String]? = ["text", "todo", "divider"],
                  removals: [Int]? = nil, sequence: UInt32 = 4, token: String? = revision) throws -> CloudFavoriteNoteBody {
            var fields: [String: Any] = ["id": 70, "sequence": sequence, "blocks": blocks, "canInsertParagraphs": true]
            if let kinds { fields["insertableBlockKinds"] = kinds }
            if let removals { fields["removableNoteBlocks"] = removals }
            if let token { fields["editRevision"] = token }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let base = try body([text("Old paragraph"), todo, image, divider, link], removals: [0, 1, 3])
        try check(base.admittedBlockRevision == revision && base.admittedParagraphRevision == nil)
        try check(base.admittedBlockInsertionKinds == [.text, .todo, .divider] && base.admittedBlockRemovals == [0, 1, 3])
        let insertions: [Edit.Insertion] = [
            .init(before: 0, value: .text("  A\r\nB  ")),
            .init(before: 0, value: .todo(text: "  New task  ", checked: false)),
            .init(before: 3, value: .divider),
            .init(before: 5, value: .todo(text: "Done", checked: true)),
        ]
        let edit = Edit(account: account, body: base, insertions: insertions, removals: [0, 3])!
        try check(edit.planned.map(\.existing) == [nil, nil, 1, 2, nil, 4, nil])
        try check(edit.planned[0].block == .text("A\nB") && edit.planned[1].block == .todo(text: "  New task  ", checked: false))
        try check(edit.planned[2].block == base.blocks[1] && edit.planned[3].block == base.blocks[2])
        try check(edit.planned[4].block == .divider && edit.planned[5].block == base.blocks[4])
        try check(edit.planned[6].block == .todo(text: "Done", checked: true))
        let command = CloudFavoriteCommand.editNoteBlocks(edit)
        try check(command.noteEdit?.account == account && command.expectedID == 70 && command.binaryMedia == nil)
        let payload = command.payload(operation: UUID())
        try check(Set(payload.keys) == ["kind", "operation", "id", "sequence", "edit_revision", "block_insertions", "block_removals"])
        try check(payload["kind"] as? String == "edit_note_blocks" && payload["edit_revision"] as? String == revision)
        let wire = payload["block_insertions"] as! [[String: Any]]
        try check(wire.map { $0["before"] as? Int } == [0, 0, 3, 5])
        try check(Set(wire[0].keys) == ["before", "kind", "text"] && wire[0]["text"] as? String == "  A\r\nB  ")
        try check(Set(wire[1].keys) == ["before", "kind", "text", "checked"] && wire[1]["checked"] as? Bool == false)
        try check(Set(wire[2].keys) == ["before", "kind"] && wire[2]["kind"] as? String == "divider")
        try check(payload["block_removals"] as? [Int] == [0, 3])
        let replaceAllWithDivider = try body([todo], kinds: ["divider"], removals: [0])
        let dividerOnly = Edit(account: account, body: replaceAllWithDivider,
                               insertions: [.init(before: 0, value: .divider)], removals: [0])!
        try check(dividerOnly.planned.map(\.block) == [.divider])
        let keepDivider = try body([text("remove"), divider], kinds: nil, removals: [0, 1])
        try check(Edit(account: account, body: keepDivider, insertions: [], removals: [0])?.planned.map(\.block) == [.divider])
        let unprovenDivider = try body([text("remove"), divider], kinds: nil, removals: [0])
        try check(Edit(account: account, body: unprovenDivider, insertions: [], removals: [0]) == nil)
        let justTodo = try body([todo], removals: [0])
        try check(Edit(account: account, body: justTodo, insertions: [], removals: [0]) == nil)
        for invalid in [
            Edit(account: account, body: base, insertions: [], removals: []),
            Edit(account: account, body: base, insertions: insertions.reversed(), removals: []),
            Edit(account: account, body: base, insertions: [], removals: [3, 0]),
            Edit(account: account, body: base, insertions: [], removals: [0, 0]),
            Edit(account: account, body: base, insertions: [], removals: [2]),
            Edit(account: account, body: base, insertions: [], removals: [4]),
            Edit(account: account, body: base, insertions: [.init(before: 6, value: .divider)], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "   ", checked: false))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "a\nb", checked: true))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "a\rb", checked: true))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "a\u{2028}b", checked: true))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "a\u{202e}b", checked: true))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .todo(text: "a\u{206a}b", checked: true))], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, value: .text(String(repeating: "x", count: 8192))),
                                                            .init(before: 0, value: .todo(text: "a", checked: false))], removals: []),
            Edit(account: account, body: base, insertions: Array(repeating: .init(before: 0, value: .divider), count: 16),
                 removals: [0]),
        ] { try check(invalid == nil) }
        let restrictKinds = try body([todo], kinds: ["divider"])
        try check(Edit(account: account, body: restrictKinds, insertions: [.init(before: 0, value: .text("not offered"))],
                       removals: []) == nil)
        let full = try body(Array(repeating: divider, count: 64), removals: [0])
        try check(Edit(account: account, body: full, insertions: [.init(before: 64, value: .divider)], removals: []) == nil)
        try check(Edit(account: account, body: full, insertions: [.init(before: 64, value: .divider)], removals: [0])?
            .planned.last?.block == .divider)
        let voice: [String: Any] = ["kind": "attachment", "attachmentType": "voice", "title": "",
                                    "format": "silk", "byteCount": 19, "openable": true]
        for unavailable in [
            try body([text("x")], kinds: ["unknown"]),
            try body([text("x")], kinds: ["text", "text"]),
            try body([image], kinds: nil, removals: [0]),
            try body([todo], kinds: nil, removals: [0, 0]),
            try body([todo], removals: [0], sequence: UInt32.max),
            try body([todo], removals: [0], token: nil),
            try body([todo, voice], removals: [0]),
        ] { try check(unavailable.admittedBlockRevision == nil) }
        let pending = try cache.begin(command)
        try check(pending.expectedSequence == 4 && pending.target == 70)
        do {
            try cache.finish(pending, receipt: .init(outcome: .needsReview, id: nil))
            preconditionFailure("uncertain structure edit cannot unlock")
        } catch CloudFavoritesCache.Issue.changed {}
        try cache.acknowledgeUncertainty(pending)
        try check(!cache.load().canEditNote(id: 70, sequence: 4) && cache.load().canEditNote(id: 70, sequence: 5))
        do { _ = try cache.begin(command); preconditionFailure("same version cannot repeat") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
    }

    private static func verifyNoteParagraphStructure(_ folder: URL) throws {
        typealias Edit = CloudFavoriteNoteParagraphEdit
        let account = "fixture-note-paragraphs"
        let revision = String(repeating: "ab", count: 32)
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let text: (String) -> [String: Any] = { ["kind": "text", "text": $0] }
        let image: [String: Any] = ["kind": "image", "position": 1]
        let pdf: [String: Any] = ["kind": "attachment", "attachmentType": "file", "title": "book.pdf",
                                      "format": "pdf", "openable": true, "byteCount": 256]
        let link: [String: Any] = ["kind": "linked_text", "runs": [
            ["text": "external", "address": "https://example.invalid/"],
        ]]
        func body(_ blocks: [[String: Any]], insert: Bool? = true, removals: [Int]? = nil,
                  sequence: UInt32 = 7, token: String? = revision) throws -> CloudFavoriteNoteBody {
            var fields: [String: Any] = ["id": 29, "sequence": sequence, "blocks": blocks]
            if let insert { fields["canInsertParagraphs"] = insert }
            if let removals { fields["removableParagraphs"] = removals }
            if let token { fields["editRevision"] = token }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self,
                from: JSONSerialization.data(withJSONObject: fields))
        }
        let base = try body([text("remove"), image, link, pdf, text("keep")], removals: [0, 4])
        let additions: [Edit.Insertion] = [.init(before: 0, text: "  First\r\nsecond\rthird  "),
                                            .init(before: 0, text: "Stable"), .init(before: 5, text: "Append")]
        let review = Edit(account: account, body: base, insertions: additions, removals: [0])!
        try check(review.insertions == additions && review.removals == [0])
        try check(review.planned.map(\.existing) == [nil, nil, 1, 2, 3, 4, nil])
        try check(review.planned[0].block == .text("First\nsecond\nthird"))
        try check(review.planned[1].block == .text("Stable") && review.planned[6].block == .text("Append"))
        try check(review.planned[2].block == base.blocks[1] && review.planned[3].block == base.blocks[2] &&
                  review.planned[4].block == base.blocks[3] && review.planned[5].block == base.blocks[4])
        let command = CloudFavoriteCommand.editNoteParagraphs(review)
        let payload = command.payload(operation: UUID())
        try check(command.noteEdit?.account == account && command.expectedID == 29 && command.binaryMedia == nil)
        try check(payload["kind"] as? String == "edit_note_paragraphs" && payload["edit_revision"] as? String == revision)
        try check(Set(payload.keys) == ["kind", "operation", "id", "sequence", "edit_revision",
                                        "paragraph_insertions", "paragraph_removals"])
        let wire = payload["paragraph_insertions"] as? [[String: Any]]
        try check(wire?.map { $0["before"] as? Int } == [0, 0, 5] && (wire?[0]["text"] as? String) == additions[0].text)
        try check(payload["paragraph_removals"] as? [Int] == [0])
        for invalid in [
            Edit(account: account, body: base, insertions: [], removals: []),
            Edit(account: account, body: base, insertions: additions.reversed(), removals: []),
            Edit(account: account, body: base, insertions: [], removals: [4, 0]),
            Edit(account: account, body: base, insertions: [], removals: [0, 0]),
            Edit(account: account, body: base, insertions: [], removals: [1]),
            Edit(account: account, body: base, insertions: [], removals: [2]),
            Edit(account: account, body: base, insertions: [.init(before: 6, text: "outside")], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, text: " \r\n ")], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, text: "a\u{202e}b")], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, text: "a\u{0000}b")], removals: []),
            Edit(account: account, body: base, insertions: [.init(before: 0, text: String(repeating: "x", count: 8193))], removals: []),
            Edit(account: account, body: base, insertions: Array(repeating: .init(before: 0, text: "x"), count: 16),
                 removals: [0]),
        ] { try check(invalid == nil) }
        let removalOnly = try body([text("remove"), pdf], insert: nil, removals: [0])
        let onlyPDF = Edit(account: account, body: removalOnly, insertions: [], removals: [0])!
        try check(onlyPDF.planned.map(\.existing) == [1] && onlyPDF.planned[0].block == removalOnly.blocks[1])
        let removalWire = CloudFavoriteCommand.editNoteParagraphs(onlyPDF).payload(operation: UUID())
        try check((removalWire["paragraph_insertions"] as? [[String: Any]])?.isEmpty == true)
        try check(Edit(account: account, body: removalOnly, insertions: additions, removals: []) == nil)
        let noContent = try body([text("remove"), text(" ")], removals: [0])
        try check(Edit(account: account, body: noContent, insertions: [], removals: [0]) == nil)
        let insertionOnly = try body([image])
        let newText = Edit(account: account, body: insertionOnly, insertions: [.init(before: 1, text: "new")], removals: [])!
        let insertionWire = CloudFavoriteCommand.editNoteParagraphs(newText).payload(operation: UUID())
        try check((insertionWire["paragraph_removals"] as? [Int])?.isEmpty == true)
        let full = try body(Array(repeating: text("x"), count: 64), removals: [0])
        try check(Edit(account: account, body: full, insertions: [.init(before: 64, text: "new")], removals: []) == nil)
        try check(Edit(account: account, body: full, insertions: [.init(before: 64, text: "new")], removals: [0])?
            .planned.last?.block == .text("new"))
        for unavailable in [
            try body([text("keep")], insert: nil, removals: [0, 0]),
            try body([link], insert: nil, removals: [0]),
            try body([text("keep")], removals: [0], sequence: UInt32.max),
            try body([text("keep")], removals: [0], token: nil),
            try body([text("keep"), ["kind": "divider"]], removals: [0]),
            try body([text("keep"), ["kind": "attachment", "attachmentType": "voice", "title": "",
                                      "format": "silk", "openable": true, "byteCount": 32]], removals: [0]),
        ] { try check(unavailable.admittedParagraphRevision == nil) }
        let pending = try cache.begin(command)
        try check(pending.expectedSequence == 7 && pending.target == 29)
        do {
            try cache.finish(pending, receipt: .init(outcome: .needsReview, id: 29))
            preconditionFailure("uncertain edit cannot unlock")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(cache.load().pending == pending)
        try cache.acknowledgeUncertainty(pending)
        try check(!cache.load().canEditNote(id: 29, sequence: 7) && cache.load().canEditNote(id: 29, sequence: 8))
        do { _ = try cache.begin(command); preconditionFailure("same version cannot repeat") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
    }

    private static func verifyNoteLinkStructure(_ folder: URL) throws {
        typealias Slot = CloudFavoriteNoteBody.LinkSlot
        typealias Input = CloudFavoriteNoteLinkStructureEdit.Value
        let mine = CloudFavoritesCache(account: "fixture-link-structure", directory: folder)
        let other = CloudFavoritesCache(account: "other-link-structure", directory: folder)
        let digest = String(repeating: "89", count: 32)
        let first = Slot(block: 1, run: 0), second = Slot(block: 2, run: 0)
        let plain: [String: Any] = ["kind": "text", "text": "保留正文"]
        let original = "https://example.test/private-old"
        let alternate = "http://example.test/second"
        func link(_ text: String = "保留现有链接", _ address: String = original) -> [String: Any] {
            ["kind": "linked_text", "runs": [["text": text, "address": address], ["text": " ", "address": NSNull()]]]
        }
        func read(_ blocks: [[String: Any]], append: Bool? = true, remove: Bool? = true,
                  slots: [Slot]? = nil, version: UInt32 = 7, token: String? = digest) throws -> CloudFavoriteNoteBody {
            var json: [String: Any] = ["id": 553, "sequence": version, "blocks": blocks]
            if let append { json["canAppendLinks"] = append }
            if let remove { json["canRemoveLinks"] = remove }
            if let slots { json["editableLinkSlots"] = slots.map { ["block": $0.block, "run": $0.run] } }
            if let token { json["editRevision"] = token }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: json))
        }
        func make(_ body: CloudFavoriteNoteBody, _ new: [Input], _ remove: [Slot: Bool] = [:]) -> CloudFavoriteNoteLinkStructureEdit? {
            .init(account: mine.account, body: body, additions: new, removals: remove)
        }
        let proposal: [Input] = [.init(text: "新网页", address: "HTTPS://Example.Test:443/new"),
                                 .init(text: "后追加", address: alternate)]
        let start = try read([plain])
        try check(start.admitsLinkAppend && start.admittedLinkRemovalSlots == nil && start.admittedLinkRevision == nil)
        let appendOnly = make(start, proposal)!
        try check(appendOnly.additions.map(\.address) == ["https://example.test/new", alternate] && appendOnly.removals.isEmpty)
        let appendPayload = CloudFavoriteCommand.editNoteLinkStructure(appendOnly).payload(operation: UUID())
        try check((appendPayload["link_removals"] as? [[String: Any]])?.isEmpty == true)
        let base = try read([plain, link(), link("另一网页", alternate)], slots: [first, second])
        try check(base.admitsLinkAppend && base.admittedLinkRemovalSlots == [first, second] &&
                  base.admittedLinkRevision != nil)
        let removalOnly = make(base, [], [second: false, first: true])!
        try check(removalOnly.removals == [.init(slot: first, keepText: true), .init(slot: second, keepText: false)])
        let removalPayload = CloudFavoriteCommand.editNoteLinkStructure(removalOnly).payload(operation: UUID())
        try check((removalPayload["link_additions"] as? [[String: Any]])?.isEmpty == true)
        let both = make(base, proposal, [second: false, first: true])!
        let command = CloudFavoriteCommand.editNoteLinkStructure(both)
        let payload = command.payload(operation: UUID())
        try check(Set(payload.keys) == ["kind", "operation", "id", "sequence", "edit_revision", "link_additions", "link_removals"] &&
                  command.kind == "edit_note_link_structure" && command.binaryMedia == nil)
        let added = payload["link_additions"] as! [[String: Any]]
        let removed = payload["link_removals"] as! [[String: Any]]
        try check(added.count == 2 && Set(added[0].keys) == ["text", "address"] &&
                  added[0]["address"] as? String == "https://example.test/new")
        try check(removed.count == 2 && Set(removed[0].keys) == ["block", "run", "keep_text"] &&
                  removed[0]["block"] as? Int == 1 && removed[0]["keep_text"] as? Bool == true &&
                  removed[1]["block"] as? Int == 2 && removed[1]["keep_text"] as? Bool == false)
        try check(make(base, []) == nil && make(base, [], [.init(block: 1, run: 1): true]) == nil)
        try check(make(base, [.init(text: " spaces ", address: alternate)]) == nil)
        try check(make(base, [.init(text: "bad scheme", address: "javascript:alert(1)")]) == nil)
        try check(make(read([plain], append: false), proposal) == nil)
        let previousOnly = try read([plain, link()], append: false, remove: true, slots: [first])
        try check(!previousOnly.admitsLinkAppend && make(previousOnly, [], [first: false]) != nil)
        let cannotRemove = try read([plain, link()], append: true, remove: false, slots: [first])
        try check(cannotRemove.admittedLinkRevision != nil && make(cannotRemove, [], [first: true]) == nil)
        try check(read([plain, link()], slots: nil).admittedLinkRemovalSlots == nil)
        try check(read([plain], version: UInt32.max).admittedLinkStructureRevision == nil)
        try check(read([plain], token: nil).admittedLinkStructureRevision == nil)
        try check(read([plain, ["kind": "divider"]], append: nil, remove: nil).admittedLinkStructureRevision == nil)
        let one = Slot(block: 0, run: 0)
        let lastLink = try read([link()], slots: [one])
        try check(make(lastLink, [], [one: false]) == nil && make(lastLink, [], [one: true]) != nil)
        try check(make(lastLink, [proposal[0]], [one: false]) != nil)
        let full = try read(Array(repeating: plain, count: 63) + [link()], slots: [.init(block: 63, run: 0)])
        try check(make(full, [proposal[0]], [.init(block: 63, run: 0): false]) != nil)
        try check(make(full, [proposal[0]], [.init(block: 63, run: 0): true]) == nil)
        let far = "https://example.test/" + String(repeating: "n", count: 2000)
        let long = Input(text: "大项", address: far)
        try check(make(start, Array(repeating: long, count: 5)) == nil)
        let nearLimit = try read(Array(repeating: link("大项", far), count: 8), slots: [one])
        try check(make(nearLimit, [long]) == nil && make(nearLimit, [long], [one: false]) != nil)

        do { _ = try other.begin(command); preconditionFailure("wrong account") }
        catch CloudFavoritesCache.Issue.changed {}
        let review = try mine.begin(command)
        try check(mine.load().pending == review && review.kind == "edit_note_link_structure" && review.expectedSequence == 7)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!files.contains { $0.contains(original) || $0.contains(digest) || $0.contains("新网页") ||
            $0.contains("link_additions") || $0.contains("link_removals") })
        do { try mine.finish(review, receipt: .init(outcome: .needsReview, id: 553)); preconditionFailure("uncertain") }
        catch CloudFavoritesCache.Issue.changed {}
        try mine.acknowledgeUncertainty(review)
        do { _ = try mine.begin(command); preconditionFailure("no old version replay") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        let newer = CloudFavoriteCommand.editNoteLinkStructure(make(try read([plain], version: 8), proposal)!)
        let accepted = try mine.begin(newer)
        try mine.finish(accepted, receipt: .init(outcome: .accepted, id: 553))
        try check(mine.load().canEditNote(id: 553, sequence: 9))
        try check(!mine.load().canEditNote(id: 553, sequence: 8))
    }

    private static func verifyNoteLinkEdit(_ folder: URL) throws {
        typealias Slot = CloudFavoriteNoteBody.LinkSlot
        typealias Value = CloudFavoriteNoteLinkEdit.Value
        let account = "fixture-link-edit"
        let mine = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "other-link-edit", directory: folder)
        let revision = String(repeating: "ec", count: 32)
        let raw = "HTTPS://Example.Test:443/"
        let existing = "https://example.test/private-old-link"
        let label = "private clickable label"
        func run(_ label: String, _ address: String?) -> [String: Any] {
            ["text": label, "address": address as Any? ?? NSNull()]
        }
        func paragraph(_ runs: [[String: Any]]) -> [String: Any] { ["kind": "linked_text", "runs": runs] }
        let rows = [["kind": "text", "text": "ordinary"], paragraph([run("start ", nil), run(label, raw),
            run(" ", nil), run("other label", existing), run(" readonly", "https://example.test/third")])]
        func read(_ rows: [[String: Any]] = rows, slots: Any? = [["block": 1, "run": 1], ["block": 1, "run": 3]],
                  sequence: UInt32 = 9, digest: String? = revision) throws -> CloudFavoriteNoteBody {
            var json: [String: Any] = ["id": 31, "sequence": sequence, "blocks": rows, "editableTextBlocks": [0],
                                       "editableMediaLayout": true]
            if let slots { json["editableLinkSlots"] = slots }
            if let digest { json["editRevision"] = digest }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let one = Slot(block: 1, run: 1), two = Slot(block: 1, run: 3)
        let source = try read()
        try check(source.admittedLinkSlots == [one, two] && source.admittedLinkRevision == revision)
        try check(source.admittedEditableIndices == [0] && source.admittedMediaLayoutRevision == revision)
        for denied in [
            try read(slots: nil), try read(slots: []), try read(slots: [["block": 1, "run": 1], ["block": 1, "run": 1]]),
            try read(slots: [["block": 1, "run": 3], ["block": 1, "run": 1]]), try read(slots: [["block": 0, "run": 0]]),
            try read(slots: [["block": 1, "run": 0]]), try read(slots: [["block": 1, "run": -1]]),
            try read(slots: [["block": 1, "run": 128]]), try read(sequence: UInt32.max), try read(digest: nil),
            try read(rows + [["kind": "divider"]], slots: nil),
            try read(rows + [["kind": "attachment", "attachmentType": "voice", "title": "inert"]])
        ] {
            try check(denied.admittedLinkSlots == nil)
        }
        try check((try? read(slots: [["block": 1, "run": 1, "href": raw]])) == nil)
        func make(_ updated: [Slot: Value], in note: CloudFavoriteNoteBody = source) -> CloudFavoriteNoteLinkEdit? {
            .init(account: account, body: note, updated: updated)
        }
        try check(make([one: .init(text: label, address: raw)]) == nil)
        try check(make([one: .init(text: "newline\nlabel", address: raw)]) == nil)
        try check(make([one: .init(text: label, address: "file:///etc/hosts")]) == nil)
        try check(make([.init(block: 1, run: 4): .init(text: "forged", address: existing)]) == nil)
        let combined = make([two: .init(text: "other label", address: "HTTPS://Example.Test:443/new"),
                             one: .init(text: "private updated label", address: raw)])!
        try check(combined.updates.map(\.slot) == [one, two])
        try check(combined.updates[0].value.address == raw &&
                  combined.updates[1].value.address == "https://example.test/new")
        let command = CloudFavoriteCommand.editNoteLinks(combined)
        let wire = command.payload(operation: UUID())
        let updates = wire["link_updates"] as! [[String: Any]]
        try check(Set(wire.keys) == ["operation", "kind", "id", "sequence", "edit_revision", "link_updates"] &&
                  wire["kind"] as? String == "edit_note_links" && command.binaryMedia == nil &&
                  updates.count == 2 && updates.allSatisfy { Set($0.keys) == ["block", "run", "text", "address"] })
        try check(updates[0]["address"] as? String == raw && updates[0]["block"] as? Int == 1 &&
                  updates[0]["run"] as? Int == 1 && updates[1]["run"] as? Int == 3)
        let longest = "https://example.test/" + String(repeating: "z", count: 2026)
        let changedSlots = (0..<5).map { Slot(block: 0, run: $0) }
        let overChanges = try read([paragraph(Array(repeating: run("small", existing), count: 5))],
                                   slots: changedSlots.map { ["block": $0.block, "run": $0.run] })
        try check(make(Dictionary(uniqueKeysWithValues: changedSlots.map { ($0, Value(text: "changed", address: longest)) }),
                       in: overChanges) == nil)
        let extra = Slot(block: 0, run: 8)
        let overFinal = try read([paragraph(Array(repeating: run("near limit", longest), count: 8) + [run("last", existing)])],
                                 slots: [["block": 0, "run": 8]])
        // Existing eight hrefs + one short href exceed 16 KiB in this fixture;
        // also cover a valid old body with room only for the old ninth href.
        try check(make([extra: .init(text: "last", address: longest)], in: overFinal) == nil)
        let shortMargin = "https://example.test/" + String(repeating: "x", count: 1980)
        let nearFinal = try read([paragraph(Array(repeating: run("near limit", shortMargin), count: 8) + [run("last", existing)])],
                                 slots: [["block": 0, "run": 8]])
        try check(nearFinal.matches(id: 31, sequence: 9))
        try check(make([extra: .init(text: "last", address: longest)], in: nearFinal) == nil)
        do { _ = try other.begin(command); preconditionFailure("wrong account") }
        catch CloudFavoritesCache.Issue.changed {}
        let review = try mine.begin(command)
        try check(mine.load().pending == review && review.expectedSequence == 9 && review.kind == "edit_note_links")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!files.contains { $0.contains("private updated label") || $0.contains(existing) ||
            $0.contains(revision) || $0.contains("link_updates") })
        do { try mine.finish(review, receipt: .init(outcome: .accepted, id: 32)); preconditionFailure("wrong id") }
        catch CloudFavoritesCache.Issue.invalidPage {}
        do { try mine.finish(review, receipt: .init(outcome: .needsReview, id: 31)); preconditionFailure("uncertain") }
        catch CloudFavoritesCache.Issue.changed {}
        try mine.acknowledgeUncertainty(review)
        do { _ = try mine.begin(command); preconditionFailure("old version cannot replay") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        let later = make([one: .init(text: "another version", address: raw)], in: try read(sequence: 10))!
        let accepted = try mine.begin(.editNoteLinks(later))
        try mine.finish(accepted, receipt: .init(outcome: .accepted, id: 31))
        try check(mine.load().canEditNote(id: 31, sequence: 11))
        try check(!mine.load().canEditNote(id: 31, sequence: 10))
    }

    private static func verifyNoteLinks() throws {
        let account = "fixture-inline-link"
        let address = "https://example.test/a?q=1#b"
        func run(_ text: String, _ address: String? = nil) -> [String: Any] {
            ["text": text, "address": address as Any? ?? NSNull()]
        }
        func row(_ runs: [[String: Any]]) -> [String: Any] { ["kind": "linked_text", "runs": runs] }
        func read(_ rows: [[String: Any]], editable: [Int] = [0]) throws -> CloudFavoriteNoteBody {
            let data: [String: Any] = ["id": 5, "sequence": 9, "blocks": rows, "editableTextBlocks": editable,
                                       "editableMediaLayout": true, "editRevision": String(repeating: "a", count: 64)]
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let text = ["kind": "text", "text": "first"]
        let linked = row([run("去 "), run("网页", address), run("。"), run("无效", "javascript:alert(1)")])
        let image: [String: Any] = ["kind": "image", "position": 1]
        let result = try read([text, linked, image])
        try check(result.matches(id: 5, sequence: 9) && result.admittedEditableIndices == [0])
        guard case .linkedText(let runs) = result.blocks[1] else { preconditionFailure("inline paragraph lost") }
        try check(runs.map(\.text) == ["去 ", "网页", "。", "无效"] &&
                  runs[1].url?.absoluteString == address && runs[0].url == nil && runs[3].url == nil)
        try check(CloudFavoriteNoteEdit(account: account, body: result, updated: [0: ""]) != nil)
        try check(CloudFavoriteNoteEdit(account: account, body: result, updated: [1: "forged"]) == nil)
        try check(read([text, linked, image], editable: [1]).admittedEditableIndices == nil)
        try check(CloudFavoriteNoteAssetEdit(account: account, body: result,
                                            layout: [.existing(2), .existing(0), .existing(1)], media: []) != nil)
        try check(CloudFavoriteNoteAssetEdit(account: account, body: result,
                                            layout: [.existing(0), .existing(2)], media: []) == nil)
        try check(CloudFavoriteNoteAssetEdit(account: account, body: result,
                                            layout: [.existing(1), .existing(0), .existing(2)], media: []) == nil)
        for bad in ["javascript:alert(1)", "file:///etc/hosts", "weixin://x", "https://u@example.test/",
                    "https://example%2etest/", "https://example.test:99999/", "https://example.test:0/",
                    "https://exa\\mple.test/", "https://example.test/a\nb", "https://example.test/a\u{202e}b"] {
            try check(FavoriteNoteWebLink.address(bad) == nil)
        }
        try check(FavoriteNoteWebLink.address("HTTPS://Example.Test:443")?.absoluteString == "https://example.test/")
        try check((try? read([row([["text": "missing address"]])])) == nil)
        try check((try? read([row([["text": "bad extra", "address": NSNull(), "html": "<a>"]])])) == nil)
        try check((try? read([row(Array(repeating: run("a"), count: 130))])) == nil)
        try check(!read([row(Array(repeating: run("a", address), count: 65))]).matches(id: 5, sequence: 9))
        let longAddress = "https://example.test/" + String(repeating: "a", count: 2000)
        try check(!read([row(Array(repeating: run("a", longAddress), count: 9))]).matches(id: 5, sequence: 9))
        func draft(_ blocks: [CloudFavoriteMixedNote.Block]) -> CloudFavoriteMixedNote? {
            .init(account: account, draftID: UUID(), revision: UUID(), title: "", blocks: blocks, media: [])
        }
        let author = draft([.link(text: "网页", address: address)])!
        let payload = (CloudFavoriteCommand.saveMixedNote(author).payload(operation: UUID())["blocks"] as! [[String: Any]])[0]
        try check(author.media.isEmpty && Set(payload.keys) == ["kind", "text", "address"] &&
                  payload["address"] as? String == address)
        try check(draft([.link(text: "a\nb", address: address)]) == nil)
        for badLabel in ["a\tb", "a\u{200b}b", "a\u{feff}b", "a\u{206f}b", "a\u{202e}b"] {
            try check(draft([.link(text: badLabel, address: address)]) == nil)
        }
        try check(draft([.link(text: String(repeating: "界", count: 86), address: address)]) == nil)
        try check(draft([.link(text: "网页", address: "javascript:alert(1)")]) == nil)
        try check(draft([.link(text: "a", address: longAddress), .text(String(repeating: "a", count: 7000))]) == nil)
        try check(draft([.link(text: "a", address: longAddress),
                         .text(String(repeating: "a", count: 8192 - 1 - longAddress.utf8.count))]) != nil)
    }

    private static func verifyNoteLocation() throws {
        let revision = String(repeating: "e6", count: 32)
        let place: [String: Any] = ["latitude": 22.542, "longitude": 114.059,
                                     "name": "深圳市民中心", "address": "福田区"]
        func read(_ rows: [[String: Any]], todos: [UInt8] = [], textEdits: [UInt8] = [0],
                  admitted: Bool = true, layout: Bool = true, decoder: JSONDecoder = JSONDecoder()) throws -> CloudFavoriteNoteBody {
            var data: [String: Any] = ["id": 841, "sequence": 42, "resourceRevision": revision, "blocks": rows]
            if admitted {
                data["editRevision"] = revision; data["editableTextBlocks"] = textEdits
                data["editableMediaLayout"] = layout; data["editableTodoBlocks"] = todos
            }
            return try decoder.decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        func row(_ metadata: [String: Any]) -> [String: Any] { ["kind": "location", "location": metadata] }
        let text = ["kind": "text", "text": "在这里见面"]
        let image: [String: Any] = ["kind": "image", "position": 1]
        let video: [String: Any] = ["kind": "video", "position": 2]
        let file: [String: Any] = ["kind": "attachment", "attachmentType": "file", "title": "附件.pdf",
                                   "format": "pdf", "byteCount": 256, "openable": true]
        let note = try read([text, image, row(place), video, file])
        try check(note.matches(id: 841, sequence: 42) && note.hasLocationBlocks && !note.hasStructuralBlocks)
        guard case .location(let found) = note.blocks[2] else { preconditionFailure("位置顺序") }
        try check(found.latitude == 22.542 && found.longitude == 114.059 &&
                  found.name == "深圳市民中心" && found.address == "福田区")
        try check(note.blocks[1] == .image(position: 1) && note.blocks[3] == .video(position: 2) &&
                  note.openableAttachment(at: 4)?.kind == .file)
        try check(note.admittedEditableIndices == [0] && note.admittedMediaLayoutRevision == revision &&
                  note.admittedTodoIndices == nil)
        try check(CloudFavoriteNoteEdit(account: "fixture-location", body: note, updated: [0: "changed"]) != nil)
        try check(CloudFavoriteNoteEdit(account: "fixture-location", body: note, updated: [2: "change location"]) == nil)
        try check(CloudFavoriteNoteAssetEdit(account: "fixture-location", body: note,
                                            layout: [.existing(2), .existing(0), .existing(1), .existing(3), .existing(4)],
                                            media: []) != nil)
        try check(CloudFavoriteNoteAssetEdit(account: "fixture-location", body: note,
                                            layout: [.existing(0), .existing(1)], media: []) != nil)
        try check(CloudFavoriteNoteAssetEdit(account: "fixture-location", body: note,
                                            layout: [.existing(2)], media: []) == nil)
        try check(read([text, row(place)], textEdits: [1]).admittedEditableIndices == nil)
        let onlyLocation = try read([row(place)])
        try check(CloudFavoriteNoteAssetEdit(account: "fixture-location", body: onlyLocation, layout: [], media: []) == nil)
        let unsupported = ["kind": "attachment", "attachmentType": "voice", "title": "保留语音"]
        let readOnly = try read([text, row(place), unsupported], todos: [1])
        try check(readOnly.admittedEditableIndices == nil && readOnly.admittedMediaLayoutRevision == nil &&
                  readOnly.admittedTodoIndices == nil)
        let withTodo = try read([text, row(place), ["kind": "todo", "text": "赴约", "checked": false]],
                                todos: [2], textEdits: [], layout: false)
        try check(CloudFavoriteNoteTodoEdit(account: "fixture-location", body: withTodo, updated: [2: true]) != nil)
        try check(withTodo.admittedTodoRevision == revision && withTodo.admittedMediaLayoutRevision == nil &&
                  withTodo.admittedEditableIndices == nil)
        let withoutToken = try read([text, row(place)], admitted: false)
        try check(withoutToken.admittedEditableIndices == nil && withoutToken.admittedMediaLayoutRevision == nil)
        let acceptedExtremes = ["latitude": -90, "longitude": 180,
                                "name": String(repeating: "a", count: 256), "address": String(repeating: "b", count: 512)] as [String: Any]
        try check(read([row(acceptedExtremes)]).matches(id: 841, sequence: 42))
        try check(read([row(["latitude": 90, "longitude": -180, "name": "", "address": ""])]).hasLocationBlocks)
        for invalid: [String: Any] in [
            ["latitude": 90.0001], ["longitude": -180.0001], ["latitude": "22.5"],
            ["name": String(repeating: "a", count: 257)], ["address": String(repeating: "界", count: 171)],
            ["name": "hidden\u{202E}label"], ["address": "a\u{206F}b"], ["name": "a\nb"],
            ["address": "a\u{0000}b"], ["url": "https://example.test"], ["position": 1]
        ] {
            let changed = place.merging(invalid) { _, updated in updated }
            try check((try? read([row(changed)])) == nil)
        }
        var missing = place
        missing.removeValue(forKey: "address")
        try check((try? read([row(missing)])) == nil)
        try check((try? read([["kind": "location", "location": place, "attachmentBlock": 2]])) == nil)
        let floats = JSONDecoder()
        floats.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity",
                                                                        negativeInfinity: "-Infinity", nan: "NaN")
        for coordinate in ["Infinity", "-Infinity", "NaN"] {
            let changed = place.merging(["latitude": coordinate]) { _, updated in updated }
            try check((try? read([row(changed)], decoder: floats)) == nil)
        }
    }

    private static func verifyTodoNoteTextEdit(_ folder: URL) throws {
        typealias Edit = CloudFavoriteNoteTodoEdit
        let account = "fixture-edit-todo-label"
        let revision = String(repeating: "af", count: 32)
        let newLabel = "本次核对后的私密待办"
        let renderedSame = "e\u{301}"
        let originalAccent = "é"
        let rows: [[String: Any]] = [
            ["kind": "todo", "text": "原说明", "checked": true],
            ["kind": "divider"],
            ["kind": "todo", "text": "只开放勾选", "checked": false],
            ["kind": "text", "text": "保持原有正文"],
            ["kind": "todo", "text": originalAccent, "checked": false],
            ["kind": "linked_text", "runs": [["text": "保持链接", "address": "https://example.invalid/"]]],
            ["kind": "image", "position": 1],
            ["kind": "todo", "text": "未开放编辑", "checked": true]
        ]
        func read(_ content: [[String: Any]] = rows, state: [UInt8]? = [0, 2, 4], labels: Any? = [0, 4],
                  token: String? = revision, sequence: UInt32 = 68) throws -> CloudFavoriteNoteBody {
            var data: [String: Any] = ["id": 749, "sequence": sequence, "blocks": content]
            data["editRevision"] = token
            data["editableTodoBlocks"] = state
            data["editableTodoTextBlocks"] = labels
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let body = try read()
        try check(body.matches(id: 749, sequence: 68) && body.admittedTodoRevision == revision)
        try check(body.admittedTodoIndices == [0, 2, 4] && body.admittedTodoTextIndices == [0, 4])
        try check(body.admittedEditableIndices == nil && body.admittedLinkRevision == nil)
        let combined = Edit(account: account, body: body, updated: [2: true, 0: false], updatedText: [4: renderedSame, 0: newLabel])!
        let command = CloudFavoriteCommand.editNoteTodos(combined)
        let control = command.payload(operation: UUID())
        let updates = control["todo_updates"] as! [[String: Any]]
        try check(combined.id == 749 && combined.sequence == 68 && combined.revision == revision && combined.account == account)
        try check(control["kind"] as? String == "edit_note_todos" && control["id"] as? UInt32 == 749 &&
                  control["sequence"] as? UInt32 == 68 && control["edit_revision"] as? String == revision)
        try check(combined.updates == [.init(block: 0, checked: false, text: newLabel), .init(block: 2, checked: true),
                                       .init(block: 4, checked: false, text: renderedSame)])
        try check(updates.map { $0["block"] as! Int } == [0, 2, 4] && updates.map { $0["checked"] as! Bool } == [false, true, false])
        try check(Set(updates[0].keys) == ["block", "checked", "text"] && Set(updates[1].keys) == ["block", "checked"] &&
                  Set(updates[2].keys) == ["block", "checked", "text"] && updates[2]["text"] != nil)
        try check((updates[2]["text"] as! String).utf8.elementsEqual(renderedSame.utf8))
        try check(Edit.Update(block: 4, checked: false, text: originalAccent) != .init(block: 4, checked: false, text: renderedSame))

        let textOnly = Edit(account: account, body: body, updated: [:], updatedText: [0: newLabel])
        try check(textOnly?.updates == [.init(block: 0, checked: true, text: newLabel)]) // untouched check
        let sameLabelOnly = Edit(account: account, body: body, updated: [0: false], updatedText: [0: "原说明"])
        try check(sameLabelOnly?.updates == [.init(block: 0, checked: false)])
        try check(Edit(account: account, body: body, updated: [0: true, 2: false], updatedText: [4: originalAccent]) == nil)
        try check(Edit(account: account, body: body, updated: [:]) == nil)
        for slot: UInt8 in [1, 2, 3, 5, 6, 7, 64] {
            try check(Edit(account: account, body: body, updated: [:], updatedText: [slot: newLabel]) == nil)
        }
        for fields: Any? in [nil, NSNull(), [], [4, 0], [0, 0], [0, 1], [0, 3], [0, 7], [0, 64]] {
            let ungated = try read(labels: fields)
            try check(ungated.admittedTodoTextIndices == nil && ungated.admittedTodoIndices == [0, 2, 4])
            try check(Edit(account: account, body: ungated, updated: [:], updatedText: [0: newLabel]) == nil)
            try check(Edit(account: account, body: ungated, updated: [0: false])?.updates == [.init(block: 0, checked: false)])
        }
        let malformed: [Any] = [true, "0", ["0"], [-1], [256]]
        for field in malformed { try check((try? read(labels: field)) == nil) }
        let unsupported = rows + [["kind": "attachment", "attachmentType": "voice", "title": "不支持编辑的资源"]]
        try check(read(unsupported).admittedTodoTextIndices == nil && read(token: nil).admittedTodoTextIndices == nil)
        try check(Edit(account: account, body: read(sequence: 0), updated: [:], updatedText: [0: newLabel]) == nil)
        for invalid in ["", "  ", "首行\n次行", "首行\r次行", "首行\u{85}次行", "首行\u{2028}次行",
                        "首行\u{2029}次行", "受限\u{202e}内容", "异常\u{ffff}内容"] {
            try check(Edit(account: account, body: body, updated: [2: true], updatedText: [0: invalid]) == nil)
        }
        let halfBudget = String(repeating: "x", count: 4096)
        try check(Edit(account: account, body: body, updated: [:], updatedText: [0: halfBudget, 4: halfBudget]) != nil)
        try check(Edit(account: account, body: body, updated: [:], updatedText: [0: halfBudget, 4: halfBudget + "!"]) == nil)
        let textLimit = try read([["kind": "todo", "text": "x", "checked": true],
                                  ["kind": "text", "text": String(repeating: "y", count: 65_535)]], state: [0], labels: [0])
        try check(textLimit.matches(id: 749, sequence: 68))
        try check(Edit(account: account, body: textLimit, updated: [:], updatedText: [0: "xx"]) == nil)
        try check(Edit(account: account, body: textLimit, updated: [0: false], updatedText: [0: "z"]) != nil)

        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: "fixture-edit-todo-label-other", directory: folder)
        do {
            _ = try other.begin(command)
            preconditionFailure("Wrong account cannot reuse a checklist label review")
        } catch CloudFavoritesCache.Issue.changed {}
        let review = try cache.begin(command)
        try check(cache.load().pending == review && review.kind == "edit_note_todos" && review.expectedSequence == 68)
        let journal = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!journal.contains { $0.contains(newLabel) || $0.contains("todo_updates") || $0.contains(revision) })
        try cache.acknowledgeUncertainty(review)
        let newer = CloudFavorite(id: 749, sequence: 69, type: 18, updated: 1, deleted: false, title: "", preview: "")
        _ = try cache.apply(.init(key: "AQ==", more: false, changes: [newer]), against: cache.load())
        do {
            _ = try cache.begin(command)
            preconditionFailure("Old label review cannot overwrite a newer checklist")
        } catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        try check(cache.load().pending == nil)
    }

    private static func verifyTodoNoteEdit(_ folder: URL) throws {
        let mine = CloudFavoritesCache(account: "fixture-checked-account", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-other-checked-account", directory: folder)
        let revision = String(repeating: "a9", count: 32)
        let content: [[String: Any]] = [
            ["kind": "todo", "text": "第一项隐私测试", "checked": false],
            ["kind": "divider"],
            ["kind": "todo", "text": "只读项\n第二行", "checked": false],
            ["kind": "image", "position": 1],
            ["kind": "todo", "text": "最后一项", "checked": true],
            ["kind": "text", "text": "既有正文"]
        ]
        func decoded(_ sequence: UInt32 = 11, indices: Any? = [0, 4], token: String? = revision,
                     blocks: [[String: Any]] = content) throws -> CloudFavoriteNoteBody {
            var json: [String: Any] = ["id": 467, "sequence": sequence, "blocks": blocks]
            if let indices { json["editableTodoBlocks"] = indices }
            if let token { json["editRevision"] = token }
            return try JSONDecoder().decode(CloudFavoriteNoteBody.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let body = try decoded()
        try check(body.matches(id: 467, sequence: 11) && body.admittedTodoIndices == [0, 4])
        try check(body.admittedTodoRevision == revision && body.admittedEditableIndices == nil &&
                  body.admittedMediaLayoutRevision == nil)
        for invalid in [
            try decoded(indices: nil), try decoded(indices: []), try decoded(indices: [4, 0]),
            try decoded(indices: [0, 0]), try decoded(indices: [0, 1]), try decoded(indices: [0, 3]),
            try decoded(indices: [0, 5]), try decoded(indices: [0, 64]),
            try decoded(token: nil), try decoded(token: revision.uppercased()),
            try decoded(blocks: content + [["kind": "attachment", "attachmentType": "voice", "title": "voice"]])
        ] {
            try check(invalid.matches(id: 467, sequence: 11) && invalid.admittedTodoRevision == nil)
            try check(CloudFavoriteNoteTodoEdit(account: mine.account, body: invalid, updated: [0: true]) == nil)
        }
        try check(CloudFavoriteNoteTodoEdit(account: mine.account, body: body, updated: [2: true]) == nil)
        try check(CloudFavoriteNoteTodoEdit(account: mine.account, body: body, updated: [0: false, 4: true]) == nil)
        let onlyChanged = CloudFavoriteNoteTodoEdit(account: mine.account, body: body, updated: [0: true, 4: true])!
        try check(onlyChanged.updates == [.init(block: 0, checked: true)])
        let edit = CloudFavoriteNoteTodoEdit(account: mine.account, body: body, updated: [4: false, 0: true])!
        let command = CloudFavoriteCommand.editNoteTodos(edit)
        let payload = command.payload(operation: UUID())
        try check(Set(payload.keys) == ["operation", "kind", "id", "sequence", "edit_revision", "todo_updates"] &&
                  payload["kind"] as? String == "edit_note_todos" && payload["id"] as? UInt32 == 467 &&
                  payload["sequence"] as? UInt32 == 11 && payload["edit_revision"] as? String == revision &&
                  command.binaryMedia == nil)
        let updates = payload["todo_updates"] as! [[String: Any]]
        try check(updates.count == 2 && updates.allSatisfy { Set($0.keys) == ["block", "checked"] })
        try check(updates[0]["block"] as? Int == 0 && updates[0]["checked"] as? Bool == true &&
                  updates[1]["block"] as? Int == 4 && updates[1]["checked"] as? Bool == false)
        do { _ = try other.begin(command); preconditionFailure("account-scoped checkbox edit") }
        catch CloudFavoritesCache.Issue.changed {}
        let review = try mine.begin(command)
        try check(review.kind == "edit_note_todos" && review.expectedSequence == 11 && review.target == 467 &&
                  review.note == nil && mine.load().pending == review)
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        try check(!contents.contains { $0.contains("第一项隐私测试") || $0.contains(revision) || $0.contains("todo_updates") })
        do { try mine.finish(review, receipt: .init(outcome: .accepted, id: 468)); preconditionFailure("wrong ID") }
        catch CloudFavoritesCache.Issue.invalidPage {}
        do { try mine.finish(review, receipt: .init(outcome: .needsReview, id: 467)); preconditionFailure("uncertain result") }
        catch CloudFavoritesCache.Issue.changed {}
        do { _ = try mine.begin(command); preconditionFailure("deduplicated pending") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        try mine.acknowledgeUncertainty(review)
        do { _ = try mine.begin(command); preconditionFailure("explicit review still consumes sequence") }
        catch CloudFavoritesCache.Issue.noteEditAlreadyHandled {}
        let later = CloudFavoriteCommand.editNoteTodos(.init(account: mine.account, body: try decoded(12), updated: [0: true])!)
        let confirmed = try mine.begin(later)
        try mine.finish(confirmed, receipt: .init(outcome: .accepted, id: 467))
        try check(try mine.load().canEditNote(id: 467, sequence: 13))
        try check(try !mine.load().canEditNote(id: 467, sequence: 12))
    }

    private static func verifyMetadataIndexWorklistResume(_ folder: URL) throws {
        typealias Target = CloudFavoriteTagIndex.Target
        typealias Entry = CloudFavoriteTagIndex.Entry
        let account = "fixture-full-favorite-metadata"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let date: UInt32 = 1_700_000_000
        let budget = 173
        func old(_ id: UInt32, sequence: UInt32? = nil) -> CloudFavorite {
            let wantsTags = id % 3 == 0
            let wantsDate = id % 3 == 1
            return .init(id: id, sequence: sequence ?? (1_000 + id), type: id % 3 == 2 ? 18 : 1,
                         updated: date, deleted: false, title: "原始标题 \(id)", preview: "原始摘要",
                         tags: wantsTags ? nil : [], tagIndexed: wantsTags ? nil : true,
                         createdAt: wantsDate ? nil : date, creationIndexed: wantsDate ? nil : true)
        }
        let oldRows = (1...budget).map { old(UInt32($0)) }
        let alreadyInspected = CloudFavorite(id: 402, sequence: 3, type: 18, updated: date, deleted: false,
            title: "已核对", preview: "", tags: nil, tagIndexed: true, creationIndexed: true,
            noteSearch: .init(rows: [], complete: false))
        let completeNonNote = CloudFavorite(id: 403, sequence: 4, type: 1, updated: date, deleted: false,
            title: "普通收藏无笔记摘要", preview: "", tags: [], tagIndexed: true, createdAt: date, creationIndexed: true)
        let unversioned = item(id: 400, seq: 0)
        let deleted = item(id: 401, seq: 8, deleted: true)
        let initial = try cache.apply(.init(key: "AQ==", more: true,
            changes: Array(oldRows.reversed()) + [unversioned, deleted, alreadyInspected, completeNonNote]), against: cache.load())
        let pending = try cache.begin(.saveText("metadata refresh must not unlock the pending write"))
        var before = try cache.load()
        let all = before.metadataIndexTargets()
        try check(all.map(\.id) == (1...budget).map(UInt32.init) && all.count == before.missingMetadataIndexCount)
        try check(all.allSatisfy { before.needsMetadataIndex($0) })
        try check(before.metadataIndexTargets(only: [172, 3, 8, 400, 401, 402, 403]).map(\.id) == [3, 8, 172])
        try check(before.metadataIndexTargets(only: []).isEmpty)
        try check(!before.needsMetadataIndex(.init(id: 400, sequence: 0)) &&
                  !before.needsMetadataIndex(.init(id: 401, sequence: 8)) &&
                  !before.needsMetadataIndex(.init(id: 402, sequence: 3)) &&
                  !before.needsMetadataIndex(.init(id: 403, sequence: 4)))
        try check(before.tagIndexTargets(excluding: []).map(\.id) == (1...20).map { UInt32($0 * 3) })
        try check(before.tagIndexTargets(excluding: [all[0]], includeCreation: true, includeNoteSearch: true) ==
                  Array(all.dropFirst().prefix(20)))
        func result(_ target: Target, in snapshot: CloudFavoritesCache.Snapshot) -> Entry {
            let row = snapshot.records[target.id]!
            return .init(id: target.id, sequence: target.sequence, inspected: true, tags: row.tags ?? ["已核对标签"],
                         createdAt: row.createdAt ?? date, creationIndexed: true,
                         noteSearch: row.type == 18 ? .init(rows: ["已核对摘要"], complete: false) : nil)
        }
        func fixedSnapshotFields(_ snapshot: CloudFavoritesCache.Snapshot) -> Bool {
            snapshot.account == initial.account && snapshot.key == initial.key && snapshot.more == initial.more &&
                snapshot.updated == initial.updated && snapshot.continuationDigests == initial.continuationDigests &&
                snapshot.pending == pending && snapshot.records[400] == unversioned && snapshot.records[401] == deleted &&
                snapshot.records[402] == alreadyInspected && snapshot.records[403] == completeNonNote
        }

        // Simulate stopping after exactly the old eight 20-record batches.
        // Uninspected and legacy partial replies must still be on the next worklist.
        for page in 0..<8 {
            let first = page * CloudFavoriteTagIndex.batchLimit
            let batch = Array(all[first..<first + CloudFavoriteTagIndex.batchLimit])
            let entries: [Entry] = batch.reversed().map { target in
                if target.id == 7 { return .init(id: target.id, sequence: target.sequence, inspected: false, tags: nil) }
                if target.id == 158 { return .init(id: target.id, sequence: target.sequence, inspected: true, tags: nil) }
                return result(target, in: before)
            }
            before = try cache.applyTagIndex(.init(entries: entries), targets: batch, against: before)
        }
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        let saved = try reopened.load()
        try check(saved == before && fixedSnapshotFields(saved))
        let work = saved.metadataIndexTargets()
        let expected = [UInt32(7), 158] + (161...budget).map(UInt32.init)
        try check(work.map(\.id) == expected && saved.missingMetadataIndexCount == expected.count)
        try check(saved.metadataIndexTargets(only: [3, 7, 160, 173, 400, 401]).map(\.id) == [7, 173])
        try check(saved.needsMetadataIndex(.init(id: 7, sequence: 1_007)) &&
                  !saved.needsMetadataIndex(.init(id: 7, sequence: 1_006)) &&
                  !saved.needsMetadataIndex(.init(id: 7, sequence: 1_008)))
        try check(saved.records[7] == initial.records[7] && saved.records[158] == initial.records[158])
        try check(!saved.needsMetadataIndex(.init(id: 3, sequence: 1_003)) &&
                  saved.records[3]?.tags == ["已核对标签"] && saved.records[4]?.favoriteDate == date &&
                  saved.records[5]?.noteSearch?.rows == ["已核对摘要"])
        for row in oldRows {
            let found = saved.records[row.id]!
            try check(found.id == row.id && found.sequence == row.sequence && found.type == row.type &&
                      found.title == row.title && found.preview == row.preview && found.updated == row.updated && !found.deleted)
        }

        var stale = work.map { result($0, in: saved) }
        stale[0] = .init(id: work[0].id, sequence: work[0].sequence - 1, inspected: true, tags: [])
        do {
            _ = try reopened.applyTagIndex(.init(entries: stale), targets: work, against: saved)
            preconditionFailure("Stale metadata response cannot skip or consume the requested version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        try check(reopened.load() == saved)
        let done = try reopened.applyTagIndex(.init(entries: work.map { result($0, in: saved) }), targets: work, against: saved)
        try check(done.metadataIndexTargets().isEmpty && done.missingMetadataIndexCount == 0 && fixedSnapshotFields(done))
        try check(reopened.load() == done)
        let changed = try reopened.apply(.init(key: "Ag==", more: false, changes: [old(7, sequence: 1_008)]), against: done)
        try check(!changed.needsMetadataIndex(.init(id: 7, sequence: 1_007)))
        try check(changed.needsMetadataIndex(.init(id: 7, sequence: 1_008)) &&
                  changed.metadataIndexTargets() == [.init(id: 7, sequence: 1_008)] && changed.pending == pending)
    }

    private static func verifyCloudFavoriteTagIndex(_ folder: URL) throws {
        let cache = CloudFavoritesCache(account: "fixture-tag-index", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-other-tag-index", directory: folder)
        let decodedLegacy = try JSONDecoder().decode(CloudFavorite.self, from: Data("""
        {"id":1,"sequence":4,"type":1,"updated":1,"deleted":false,"title":"","preview":"hello"}
        """.utf8))
        try check(decodedLegacy.valid && decodedLegacy.tags == nil && decodedLegacy.tagIndexed == nil)
        let initial = try cache.apply(.init(key: "AQ==", more: true, changes: [
            decodedLegacy, item(id: 2, seq: 3), item(id: 5, seq: 1),
            item(id: 3, seq: 0), item(id: 4, seq: 2, deleted: true)
        ]), against: cache.load())
        let targets = initial.tagIndexTargets(excluding: [])
        try check(targets.map(\.id) == [1, 2, 5] && initial.missingTagIndexCount == 3)
        try check(initial.tagIndexTargets(excluding: [targets[0]]).map(\.id) == [2, 5])
        let old = CloudFavoriteTagIndex.Target(id: 3, sequence: 0)
        let terminal: CloudFavoriteTagIndex = .init(entries: [.init(id: 3, sequence: 0, inspected: false, tags: nil)])
        try check(terminal.matches([old]))
        try check(try cache.applyTagIndex(terminal, targets: [old], against: initial) == initial)
        try check(!CloudFavoriteTagIndex(entries: [.init(id: 3, sequence: 0, inspected: true, tags: [])]).matches([old]))
        try check(!CloudFavoriteTagIndex.validTargets([targets[0], .init(id: targets[0].id, sequence: 2)]))
        try check(!CloudFavoriteTagIndex.validTargets([.init(id: 0, sequence: 1)]))
        try check(!CloudFavoriteTagIndex.validTargets((1...21).map { .init(id: $0, sequence: 1) }))
        let review = try cache.begin(.saveText("pending and preserved"))
        let immediatelyBefore = try cache.load()
        let indexed = try JSONDecoder().decode(CloudFavoriteTagIndex.self, from: Data("""
        {"entries":[{"id":5,"sequence":1,"inspected":true,"tags":[]},
                    {"id":1,"sequence":4,"inspected":true,"tags":["旅行"]},
                    {"id":2,"sequence":3,"inspected":false,"tags":null}]}
        """.utf8))
        try check(indexed.matches(targets) && indexed.matches(Array(targets.reversed())))
        try check(!indexed.matches([.init(id: 1, sequence: 3), targets[1], targets[2]]))
        try check(!indexed.matches(Array(targets.dropFirst())))
        let invalid: [CloudFavoriteTagIndex] = [
            .init(entries: [.init(id: 1, sequence: 4, inspected: false, tags: ["untrusted"])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: [String(repeating: "界", count: 27)])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: [""])]),
            .init(entries: [.init(id: 1, sequence: 4, inspected: true, tags: Array(repeating: "a", count: 13))]),
        ]
        for page in invalid { try check(!page.matches([targets[0]])) }
        try check(CloudFavoriteTagIndex.validTags(["alpha\u{200B}beta", "甲，乙"]))
        try check(!CloudFavoriteTagIndex.validTags(["alpha\u{202E}beta"]) && !CloudFavoriteTagIndex.validTags([" trimmed "]))
        do {
            _ = try cache.applyTagIndex(indexed, targets: targets, against: initial)
            preconditionFailure("An obsolete snapshot cannot alter the tag index")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            _ = try other.applyTagIndex(indexed, targets: targets, against: immediatelyBefore)
            preconditionFailure("An index cannot be projected into another account")
        } catch CloudFavoritesCache.Issue.changed {}
        let after = try cache.applyTagIndex(indexed, targets: targets, against: immediatelyBefore)
        try check(after.pending == review && after.key == initial.key && after.more == initial.more &&
                  after.updated == initial.updated && after.records[4] == initial.records[4])
        try check(after.records[1]?.tags == ["旅行"] && after.records[1]?.matchesSearch("旅行") == true)
        try check(after.records[1]?.matchesSearch("hello", exactTag: "旅行") == true)
        try check(after.records[1]?.matchesSearch("hello", exactTag: "旅") == false)
        try check(after.records[1]?.matchesSearch("other", exactTag: "旅行") == false)
        try check(after.records[2]?.matchesSearch("", exactTag: "旅行") == false)
        let manyLabels = (1...30).map { id in
            var favorite = item(id: UInt32(id), seq: 1)
            favorite.tags = ["标签 \(id)", "常见标签"]
            favorite.tagIndexed = true
            return favorite
        }
        let choices = CloudFavorite.tagChoices(in: manyLabels)
        try check(choices.more && choices.labels.count == 24 && Set(choices.labels).count == 24)
        try check(!choices.labels.contains("标签 30") && manyLabels.last?.matchesSearch("标签 30") == true)
        try check(after.records[2]?.tagIndexed == nil && after.records[2]?.tags == nil)
        try check(after.records[5]?.tagIndexed == true && after.records[5]?.tags == [])
        try check(after.missingTagIndexCount == 1 && after.tagIndexTargets(excluding: [targets[1]]).isEmpty)
        try check(try cache.load() == after)
        let inspectedUnknown = CloudFavoriteTagIndex(entries: [.init(id: 2, sequence: 3, inspected: true, tags: nil)])
        let incomplete = try cache.applyTagIndex(inspectedUnknown, targets: [targets[1]], against: after)
        try check(incomplete.records[2]?.tagIndexed == true && incomplete.records[2]?.tags == nil)
        try check(incomplete.missingTagIndexCount == 0)
        var sameVersionEnriched = item(id: 2, seq: 3)
        sameVersionEnriched.tagIndexed = true
        sameVersionEnriched.tags = ["周末"]
        let delta = try cache.apply(.init(key: "Ag==", more: false, changes: [decodedLegacy, sameVersionEnriched]),
                                    against: incomplete)
        try check(delta.records[1]?.tags == ["旅行"] && delta.records[2]?.tags == ["周末"])
        var conflict = sameVersionEnriched
        conflict.tags = ["相同序号的不同标签"]
        do {
            _ = try cache.apply(.init(key: "Aw==", more: false, changes: [conflict]), against: delta)
            preconditionFailure("An indexed tag list cannot conflict on the same version")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let tombstone = try cache.apply(.init(key: "Aw==", more: false, changes: [item(id: 1, seq: 5, deleted: true)]),
                                        against: delta)
        try check(tombstone.records[1]?.tags == nil && tombstone.records[1]?.tagIndexed == nil &&
                  tombstone.favorites.allSatisfy { $0.id != 1 } && tombstone.pending == review)
        do {
            _ = try cache.applyTagIndex(.init(entries: [indexed.entries[1]]), targets: [targets[0]], against: tombstone)
            preconditionFailure("A past tag result cannot revive a deleted favorite")
        } catch CloudFavoritesCache.Issue.changed {}
    }

    private static func verifyCloudNoteMedia() throws {
        let decoder = JSONDecoder()
        func read(kind: String, format: String, byteCount: UInt64, position: UInt8 = 2) throws -> CloudFavoriteNoteMedia {
            let raw = try JSONSerialization.data(withJSONObject: ["id": 3, "sequence": 10, "position": position,
                "kind": kind, "format": format, "byteCount": byteCount])
            return try decoder.decode(CloudFavoriteNoteMedia.self, from: raw)
        }
        let jpeg = try read(kind: "image", format: "jpeg", byteCount: 16 * 1024 * 1024)
        try check(jpeg.matches(id: 3, sequence: 10, position: 2, kind: .image))
        try check(!jpeg.matches(id: 4, sequence: 10, position: 2, kind: .image))
        try check(!jpeg.matches(id: 3, sequence: 11, position: 2, kind: .image))
        try check(!jpeg.matches(id: 3, sequence: 10, position: 1, kind: .image))
        try check(!jpeg.matches(id: 3, sequence: 10, position: 2, kind: .video))
        try check(!read(kind: "image", format: "jpg", byteCount: 16 * 1024 * 1024 + 1)
            .matches(id: 3, sequence: 10, position: 2, kind: .image))
        try check(!read(kind: "image", format: "mp4", byteCount: 16).matches(id: 3, sequence: 10, position: 2, kind: .image))
        try check(!read(kind: "video", format: "png", byteCount: 16).matches(id: 3, sequence: 10, position: 2, kind: .video))
        let videoCap = CloudFavoriteNoteMedia.maxBytes
        try check(read(kind: "video", format: "mp4", byteCount: videoCap).matches(id: 3, sequence: 10, position: 2, kind: .video))
        try check(!read(kind: "video", format: "mp4", byteCount: videoCap + 1).matches(id: 3, sequence: 10, position: 2, kind: .video))
        try check(!read(kind: "video", format: "mp4", byteCount: 0).matches(id: 3, sequence: 10, position: 2, kind: .video))
        try check(!read(kind: "video", format: "mp4", byteCount: 150, position: 0).matches(id: 3, sequence: 10, position: 0, kind: .video))
        do {
            _ = try read(kind: "image", format: "html", byteCount: 10)
            preconditionFailure("Unrecognized formats cannot become renderable note media")
        } catch is DecodingError {}

        func inline(kind: String, format: String, byteCount: UInt64, index: UInt8? = 0,
                    position: UInt8? = nil) throws -> CloudFavoriteNoteMedia {
            var fields: [String: Any] = ["id": 3, "sequence": 10, "kind": kind, "format": format, "byteCount": byteCount]
            if let index { fields["attachmentBlock"] = index }
            if let position { fields["position"] = position }
            return try decoder.decode(CloudFavoriteNoteMedia.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let cap = CloudFavoriteNoteMedia.maxBytes
        let file = try inline(kind: "file", format: "file", byteCount: cap)
        try check(file.matches(id: 3, sequence: 10, attachmentBlock: 0, kind: .file, advertisedBytes: cap))
        try check(!file.matches(id: 3, sequence: 10, position: 0, kind: .file))
        try check(!file.matches(id: 4, sequence: 10, attachmentBlock: 0, kind: .file, advertisedBytes: cap))
        try check(!file.matches(id: 3, sequence: 11, attachmentBlock: 0, kind: .file, advertisedBytes: cap))
        try check(!file.matches(id: 3, sequence: 10, attachmentBlock: 1, kind: .file, advertisedBytes: cap))
        try check(!file.matches(id: 3, sequence: 10, attachmentBlock: 0, kind: .file, advertisedBytes: cap - 1))
        let voiceCap = CloudFavoriteNoteMedia.Kind.voice.maxBytes
        let voice = try inline(kind: "voice", format: "silk", byteCount: voiceCap, index: 63)
        try check(voice.matches(id: 3, sequence: 10, attachmentBlock: 63, kind: .voice, advertisedBytes: voiceCap))
        try check(!voice.matches(id: 3, sequence: 10, attachmentBlock: 63, kind: .file, advertisedBytes: voiceCap))
        for bad in [
            try inline(kind: "file", format: "silk", byteCount: 40),
            try inline(kind: "image", format: "jpg", byteCount: 40),
            try inline(kind: "file", format: "file", byteCount: 40, position: 1),
            try inline(kind: "file", format: "file", byteCount: 40, index: nil),
            try inline(kind: "file", format: "file", byteCount: 40, index: 64)
        ] {
            try check(!bad.matches(id: 3, sequence: 10, attachmentBlock: bad.attachmentBlock ?? 0,
                                   kind: .file, advertisedBytes: 40))
        }
        let tooLong = try inline(kind: "voice", format: "silk", byteCount: voiceCap + 1)
        try check(!tooLong.matches(id: 3, sequence: 10, attachmentBlock: 0, kind: .voice, advertisedBytes: voiceCap + 1))
        let dual = try inline(kind: "video", format: "mp4", byteCount: 32, position: 2)
        try check(!dual.matches(id: 3, sequence: 10, position: 2, kind: .video))

        let mp4: [UInt8] = [0, 0, 0, 24] + "ftypisom".utf8 + [0, 0, 0, 0] + "mp42iso6".utf8
        try check(CloudFavoriteNoteMedia.validMP4Header(mp4[...]))
        try check(!CloudFavoriteNoteMedia.validMP4Header(mp4.dropLast()))
        var mov = mp4
        mov.replaceSubrange(8..<12, with: "qt  ".utf8)
        try check(!CloudFavoriteNoteMedia.validMP4Header(mov[...]))
        var malformed = mp4
        malformed[3] = 23
        try check(!CloudFavoriteNoteMedia.validMP4Header(malformed[...]))
    }

    static func verifyFavoriteChatRecord() throws {
        let revision = String(repeating: "ab", count: 32)
        let otherRevision = String(repeating: "cd", count: 32)
        let decoder = JSONDecoder()
        func row(_ fields: [String: Any] = [:]) -> [String: Any] {
            let defaults: [String: Any] = ["kind": 1, "sender": "", "time": "", "title": "", "text": "", "depth": 0]
            return defaults.merging(fields, uniquingKeysWith: { _, new in new })
        }
        func read(_ rows: [[String: Any]], _ fields: [String: Any] = [:]) throws -> CloudFavoriteChatRecord {
            let defaults: [String: Any] = ["id": 7, "sequence": 21, "revision": revision, "title": "",
                                          "entries": rows, "truncated": false]
            let data = try JSONSerialization.data(withJSONObject: defaults.merging(fields, uniquingKeysWith: { _, new in new }))
            return try decoder.decode(CloudFavoriteChatRecord.self, from: data)
        }
        func detail(_ fields: [String: Any] = [:]) throws -> CloudFavoriteRecord {
            let defaults: [String: Any] = ["id": 7, "sequence": 21, "deleted": false, "title": "", "body": "",
                "editableText": false, "editableLink": false, "rich": ["parts": [], "truncated": false, "noteDocument": false]]
            let data = try JSONSerialization.data(withJSONObject: defaults.merging(fields, uniquingKeysWith: { _, new in new }))
            return try decoder.decode(CloudFavoriteRecord.self, from: data)
        }
        let rows = [
            row(["sender": "微信标注 👩‍🔬", "time": "来源标注的时间", "text": "first\n第二行"]),
            row(["kind": 2, "title": "图片占位", "depth": 1, "address": NSNull()]),
            row(["kind": 5, "title": "网页", "address": "https://example.invalid/page?key=one", "depth": 4]),
        ]
        let transcript = try read(rows, ["title": "合并聊天", "truncated": true])
        try check(transcript.matches(id: 7, sequence: 21, revision: revision))
        try check(!transcript.matches(id: 8, sequence: 21, revision: revision))
        try check(!transcript.matches(id: 7, sequence: 22, revision: revision))
        try check(!transcript.matches(id: 7, sequence: 21, revision: otherRevision))
        try check(transcript.title == "合并聊天" && transcript.truncated)
        try check(transcript.entries.map(\.kind) == [1, 2, 5] && transcript.entries.map(\.depth) == [0, 1, 4])
        let first = transcript.entries[0]
        try check(first.sender == "微信标注 👩‍🔬" && first.time == "来源标注的时间" && first.text == "first\n第二行")
        try check(transcript.entries[1].webAddress == nil)
        try check(transcript.entries[2].webAddress?.absoluteString == "https://example.invalid/page?key=one")
        try check(try read([]).entries.isEmpty)
        try check(try read(Array(repeating: row(), count: 128)).entries.count == 128)
        try check((try? read(Array(repeating: row(), count: 129))) == nil)
        let maximumRow = row(["text": String(repeating: "x", count: 2048)])
        try check(try read(Array(repeating: maximumRow, count: 32)).entries.count == 32)
        try check((try? read(Array(repeating: maximumRow, count: 32), ["title": "x"])) == nil)
        try check((try? read(Array(repeating: maximumRow, count: 33))) == nil)
        for invalid in [
            row(["kind": -1]), row(["kind": 0]), row(["depth": 5]), row(["text": NSNull()]),
            row(["sender": "unsafe\u{202e}"]), row(["kind": 1, "address": "https://example.invalid/"]),
            row(["senderID": "private"]), row(["cdnkey": "private"]),
            row(["sender": String(repeating: "x", count: 257)]), row(["time": String(repeating: "x", count: 129)]),
            row(["title": String(repeating: "文", count: 86)]), row(["text": String(repeating: "x", count: 2049)]),
            row(["kind": 5, "address": "http://user@example.invalid/"]), row(["kind": 5, "address": "javascript:alert(1)"]),
            row(["kind": 5, "address": "file:///private/"]), row(["kind": 5, "address": "https://%65xample.invalid/"]),
            row(["kind": 5, "address": "https://example.invalid/" + String(repeating: "x", count: 2048)]),
        ] {
            try check((try? read([invalid])) == nil)
        }
        for invalid: [String: Any] in [
            ["id": 0], ["sequence": 0], ["revision": revision.uppercased()], ["revision": otherRevision + "0"],
            ["title": String(repeating: "x", count: 257)], ["sourcePacket": "private"],
        ] {
            try check((try? read(rows, invalid)) == nil)
        }
        let enabled = try detail(["chatRecordRevision": revision])
        try check(enabled.valid && enabled.openableChatRecord(type: 14) == revision)
        for wrongType: Int32 in [1, 2, 3, 4, 8, 16, 18, 20] {
            try check(enabled.openableChatRecord(type: wrongType) == nil)
        }
        try check(try detail().valid && detail().openableChatRecord(type: 14) == nil)
        for invalid: [String: Any] in [
            ["chatRecordRevision": revision, "sequence": 0], ["chatRecordRevision": revision, "deleted": true],
            ["chatRecordRevision": revision.uppercased()],
            ["chatRecordRevision": revision, "rich": ["parts": [], "truncated": false, "noteDocument": true]],
        ] {
            let record = try detail(invalid)
            try check(!record.valid && record.openableChatRecord(type: 14) == nil)
        }

        func original(_ kind: String, _ format: String, _ length: UInt64, name: String? = nil,
                      profile: String? = nil) -> [String: Any] {
            var fields: [String: Any] = ["kind": kind, "format": format, "byteCount": length]
            if let name { fields["name"] = name }
            if let profile { fields["profile"] = profile }
            return fields
        }
        let picture = row(["kind": 2, "original": original("image", "png", 100)])
        let movie = row(["kind": 4, "original": original("video", "mp4", 1024)])
        let voice = row(["kind": 3, "original": original("voice", "silk", 11)])
        let chatVoice = row(["kind": 20, "original": original("voice", "silk", 12)])
        let file = row(["kind": 8, "original": original("file", "file", 13, name: "报告.PDF")])
        let sight = row(["kind": 15, "original": original("video", "mp4", 1024, profile: "sight")])
        let media = try read([picture, movie, voice, chatVoice, file, row(["kind": 15, "original": NSNull()]), sight])
        try check(media.openableOriginal(at: 0)?.kind == .image && media.openableOriginal(at: 1)?.kind == .video)
        try check(media.openableOriginal(at: 2)?.kind == .voice && media.openableOriginal(at: 3)?.kind == .voice)
        try check(media.openableOriginal(at: 4)?.stagingName == "报告.PDF")
        try check(media.openableOriginal(at: 5) == nil && media.openableOriginal(at: 128) == nil)
        try check(media.openableOriginal(at: 6)?.profile == .sight &&
                  media.openableOriginal(at: 6)?.stagingName == "wechat-favorite-short-video.mp4")
        let last = try read(Array(repeating: row(), count: 127) + [picture])
        try check(last.openableOriginal(at: 127)?.format == .png && last.openableOriginal(at: 128) == nil)
        let escapedFile = try read([row(["kind": 8, "original": original("file", "file", 13, name: "../../report.pdf")])])
        try check(escapedFile.openableOriginal(at: 0)?.stagingName == "wechat-favorite-file.bin")
        try check((try? read(Array(repeating: maximumRow, count: 32) + [file])) == nil)
        for invalid in [
            row(["kind": 2, "depth": 1, "original": original("image", "png", 100)]),
            row(["kind": 4, "original": original("video", "mp4", 1024, profile: "sight")]),
            row(["kind": 15, "original": original("video", "mp4", 1024)]),
            row(["kind": 15, "original": original("video", "mp4", 1024, profile: "unknown")]),
            row(["kind": 15, "original": original("video", "png", 1024, profile: "sight")]),
            row(["kind": 15, "original": original("video", "mp4", 0, profile: "sight")]),
            row(["kind": 15, "original": original("video", "mp4", 25_165_825, profile: "sight")]),
            row(["kind": 15, "original": original("video", "mp4", 1024, name: "other.mp4", profile: "sight")]),
            row(["kind": 15, "depth": 1, "original": original("video", "mp4", 1024, profile: "sight")]),
            row(["kind": 16, "original": original("video", "mp4", 1024, profile: "sight")]),
            row(["kind": 20, "original": original("video", "mp4", 1024)]),
            row(["kind": 3, "original": original("voice", "silk", 10)]),
            row(["kind": 3, "original": original("voice", "silk", 2097153)]),
            row(["kind": 20, "original": original("voice", "silk", 13, name: "unexpected.silk")]),
            row(["kind": 2, "original": original("image", "png", 16777217)]),
            row(["kind": 8, "original": original("file", "file", 25165825)]),
            row(["kind": 8, "original": ["kind": "file", "format": "file", "byteCount": 13, "revision": revision]]),
            row(["kind": 8, "original": ["kind": "file", "format": "file", "byteCount": 13, "cdn": "private"]]),
        ] {
            try check((try? read([invalid])) == nil)
        }
        func receipt(_ fields: [String: Any] = [:]) throws -> CloudFavoriteNoteMedia {
            let defaults: [String: Any] = ["id": 7, "sequence": 21, "chatRecordEntry": 0, "chatRecordRevision": revision,
                                          "kind": "image", "format": "png", "byteCount": 100]
            let value = defaults.merging(fields, uniquingKeysWith: { _, new in new })
            return try decoder.decode(CloudFavoriteNoteMedia.self, from: JSONSerialization.data(withJSONObject: value))
        }
        try check(try receipt().matches(chatRecord: media, entry: 0))
        try check(try receipt(["chatRecordEntry": 127]).matches(chatRecord: last, entry: 127))
        try check(try receipt(["chatRecordEntry": 2, "kind": "voice", "format": "silk", "byteCount": 11])
            .matches(chatRecord: media, entry: 2))
        try check(try receipt(["chatRecordEntry": 4, "kind": "file", "format": "file", "byteCount": 13])
            .matches(chatRecord: media, entry: 4))
        let shortReceipt: [String: Any] = ["chatRecordEntry": 6, "kind": "video", "format": "mp4", "byteCount": 1024,
                                           "profile": "sight"]
        try check(receipt(shortReceipt).matches(chatRecord: media, entry: 6))
        for invalid: [String: Any] in [
            ["profile": NSNull()], ["chatRecordEntry": 1], ["chatRecordEntry": 5], ["id": 8],
            ["sequence": 20], ["chatRecordRevision": otherRevision], ["format": "png"], ["byteCount": 1023],
            ["position": 1], ["attachmentBlock": 0], ["standaloneRevision": revision]
        ] {
            let contradictory = shortReceipt.merging(invalid) { _, new in new }
            try check(!receipt(contradictory).matches(chatRecord: media, entry: 6))
        }
        let wrongProfile = shortReceipt.merging(["chatRecordEntry": 1]) { _, new in new }
        try check(!receipt(wrongProfile).matches(chatRecord: media, entry: 1))
        for invalid: [String: Any] in [
            ["id": 8], ["sequence": 22], ["chatRecordRevision": otherRevision], ["chatRecordRevision": NSNull()],
            ["chatRecordEntry": NSNull()], ["chatRecordEntry": 1], ["chatRecordEntry": 128], ["byteCount": 101],
            ["kind": "video"], ["format": "jpeg"], ["profile": "sight"], ["position": 1], ["attachmentBlock": 0],
            ["standaloneRevision": revision],
        ] {
            try check(try !receipt(invalid).matches(chatRecord: media, entry: 0))
        }
        let mixedNote = try receipt(["position": 1, "chatRecordRevision": NSNull()])
        try check(!mixedNote.matches(id: 7, sequence: 21, position: 1, kind: .image))
        let mixedNoteVoice = try receipt(["attachmentBlock": 0, "kind": "voice", "format": "silk", "byteCount": 11,
                                          "chatRecordEntry": NSNull()])
        try check(!mixedNoteVoice.matches(id: 7, sequence: 21, attachmentBlock: 0, kind: .voice, advertisedBytes: 11))
        let imageDescriptor = try decoder.decode(CloudFavoriteStandaloneOriginal.self,
            from: JSONSerialization.data(withJSONObject: ["kind": "image", "format": "png", "byteCount": 100, "revision": revision]))
        let mixedStandalone = try receipt(["standaloneRevision": revision])
        try check(!mixedStandalone.matches(id: 7, sequence: 21, standalone: imageDescriptor))
        let bare = Data("#!SILK_V3".utf8) + Data([1, 0, 0])
        try check(CloudFavoriteNoteMedia.VoiceSource.chatRecord.acceptsPrefix(bare))
        for prefix: UInt8 in [0, 1, 2, 3, 4, 255] {
            try check(CloudFavoriteNoteMedia.VoiceSource.chatRecord.acceptsPrefix(Data([prefix]) + bare) ==
                      [0, 2, 3].contains(prefix))
        }
    }

    static func verifyStandaloneFavoriteOriginal() throws {
        let decoder = JSONDecoder()
        let revision = String(repeating: "4a", count: 32)
        let imageBytes = CloudFavoriteNoteMedia.Kind.image.maxBytes
        let videoBytes = CloudFavoriteNoteMedia.Kind.video.maxBytes
        let fileBytes = CloudFavoriteNoteMedia.Kind.file.maxBytes
        let voiceBytes = CloudFavoriteNoteMedia.Kind.voice.maxBytes
        let bareSilk = Data("#!SILK_V3".utf8) + Data([1, 0, 0])
        try check(CloudFavoriteNoteMedia.VoiceSource.note.acceptsPrefix(bareSilk))
        try check(CloudFavoriteNoteMedia.VoiceSource.noteChatVoice.acceptsPrefix(bareSilk))
        try check(CloudFavoriteNoteMedia.VoiceSource.standalone.acceptsPrefix(bareSilk))
        for prefix: UInt8 in [0, 1, 2, 3, 4, 255] {
            let framed = Data([prefix]) + bareSilk
            try check(CloudFavoriteNoteMedia.VoiceSource.note.acceptsPrefix(framed) == (prefix == 2))
            try check(CloudFavoriteNoteMedia.VoiceSource.noteChatVoice.acceptsPrefix(framed) == [0, 2, 3].contains(prefix))
            try check(CloudFavoriteNoteMedia.VoiceSource.standalone.acceptsPrefix(framed) == [0, 2, 3].contains(prefix))
        }
        try check(!CloudFavoriteNoteMedia.VoiceSource.standalone.acceptsPrefix(Data([0, 2]) + bareSilk))
        try check(!CloudFavoriteNoteMedia.VoiceSource.noteChatVoice.acceptsPrefix(Data([0, 2]) + bareSilk))
        func decode<T: Decodable>(_ type: T.Type, _ fields: [String: Any]) throws -> T {
            try decoder.decode(type, from: JSONSerialization.data(withJSONObject: fields))
        }
        func descriptor(_ kind: String, _ format: String, _ bytes: UInt64, token: String? = nil,
                        name: String? = nil, profile: String? = nil) -> [String: Any] {
            var fields: [String: Any] = ["kind": kind, "format": format, "byteCount": bytes, "revision": token ?? revision]
            if let name { fields["name"] = name }
            if let profile { fields["profile"] = profile }
            return fields
        }
        func record(_ original: [String: Any]? = nil, sequence: UInt32 = 7,
                    deleted: Bool = false, note: Bool = false) throws -> CloudFavoriteRecord {
            var fields: [String: Any] = ["id": 4, "sequence": sequence, "deleted": deleted,
                "title": "", "body": "", "editableText": false, "editableLink": false,
                "rich": ["parts": [], "truncated": false, "noteDocument": note]]
            if let original { fields["standaloneOriginal"] = original }
            return try decode(CloudFavoriteRecord.self, fields)
        }
        let image = try record(descriptor("image", "jpeg", imageBytes))
        let jpeg = image.openableStandaloneOriginal(type: 2)!
        try check(image.valid && jpeg.stagingName == "wechat-favorite-image.jpeg")
        try check(image.openableStandaloneOriginal(type: 4) == nil && image.openableStandaloneOriginal(type: 18) == nil)
        let video = try record(descriptor("video", "mp4", videoBytes))
        let mp4 = video.openableStandaloneOriginal(type: 4)!
        try check(video.valid && mp4.stagingName == "wechat-favorite-video.mp4")
        try check(video.openableStandaloneOriginal(type: 2) == nil && video.openableStandaloneOriginal(type: 16) == nil)
        let shortVideo = try record(descriptor("video", "mp4", videoBytes, profile: "sight"))
        let sight = shortVideo.openableStandaloneOriginal(type: 16)!
        try check(shortVideo.valid && sight.profile == .sight && sight.stagingName == "wechat-favorite-short-video.mp4")
        for wrongType: Int32 in [2, 3, 4, 8, 18, 20] {
            try check(shortVideo.openableStandaloneOriginal(type: wrongType) == nil)
        }
        do {
            _ = try record(descriptor("video", "mp4", videoBytes, profile: "unknown"))
            preconditionFailure("unknown videos cannot become a verified original")
        } catch is DecodingError {}
        let file = try record(descriptor("file", "file", fileBytes, name: "收藏记录.PDF"))
        let opaque = file.openableStandaloneOriginal(type: 8)!
        try check(file.valid && opaque.stagingName == "收藏记录.PDF")
        try check(file.openableStandaloneOriginal(type: 2) == nil && file.openableStandaloneOriginal(type: 18) == nil)
        let voice = try record(descriptor("voice", "silk", voiceBytes))
        let silk = voice.openableStandaloneOriginal(type: 3)!
        try check(voice.valid && silk.stagingName == "wechat-favorite-voice.silk")
        try check(voice.openableStandaloneOriginal(type: 4) == nil && voice.openableStandaloneOriginal(type: 20) == nil)
        for name in [nil, "", "../../track.mp4", #"Album\picture.jpg"#, "C:book.pdf", ".hide.pdf", " name.pdf",
                     "evil.exe", "name." + String(repeating: "a", count: 16), "a\u{202e}b.pdf",
                     "line\u{2028}break.pdf", "quote\".pdf", String(repeating: "倍", count: 44) + ".pdf"] as [String?] {
            let safe = try record(descriptor("file", "file", 42, name: name))
            try check(safe.valid && safe.openableStandaloneOriginal(type: 8)?.stagingName == "wechat-favorite-file.bin")
        }
        try check(try record().valid && record().openableStandaloneOriginal(type: 2) == nil)
        try check(try record(sequence: 0).valid && record(sequence: 0).openableStandaloneOriginal(type: 2) == nil)
        try check(try record(deleted: true).valid && record(deleted: true).openableStandaloneOriginal(type: 2) == nil)
        for fields in [
            descriptor("image", "mp4", imageBytes), descriptor("video", "png", imageBytes),
            descriptor("image", "jpeg", imageBytes + 1), descriptor("video", "mp4", videoBytes + 1),
            descriptor("image", "png", 0), descriptor("image", "jpg", imageBytes, token: revision.uppercased()),
            descriptor("image", "jpg", imageBytes, token: String(revision.dropLast())),
            descriptor("file", "silk", 1), descriptor("voice", "file", 1),
            descriptor("file", "file", fileBytes + 1), descriptor("voice", "silk", voiceBytes + 1),
            descriptor("voice", "silk", voiceBytes, name: "should-not-be-present.silk"),
            descriptor("image", "png", imageBytes, name: "unexpected.png"),
            descriptor("file", "file", fileBytes, name: String(repeating: "a", count: 257)),
            descriptor("image", "jpeg", imageBytes, profile: "sight"),
            descriptor("voice", "silk", voiceBytes, profile: "sight"),
            descriptor("file", "file", fileBytes, profile: "sight"),
            descriptor("video", "mp4", videoBytes + 1, profile: "sight"),
            descriptor("video", "mp4", videoBytes, name: "unexpected.mp4", profile: "sight"),
        ] {
            let invalid = try record(fields)
            try check(!invalid.valid && invalid.openableStandaloneOriginal(type: 2) == nil)
        }
        for invalid in [
            try record(descriptor("image", "jpg", 100), sequence: 0),
            try record(descriptor("image", "jpg", 100), deleted: true),
            try record(descriptor("image", "png", 100), note: true),
        ] {
            try check(!invalid.valid && invalid.openableStandaloneOriginal(type: 2) == nil)
        }
        try check(try record(descriptor("image", "png", imageBytes)).openableStandaloneOriginal(type: 2) != nil)
        func receipt(_ overrides: [String: Any] = [:]) throws -> CloudFavoriteNoteMedia {
            let fields: [String: Any] = ["id": 4, "sequence": 7, "standaloneRevision": revision,
                "kind": "image", "format": "jpeg", "byteCount": imageBytes]
            return try decode(CloudFavoriteNoteMedia.self, fields.merging(overrides, uniquingKeysWith: { _, new in new }))
        }
        try check(try receipt().matches(id: 4, sequence: 7, standalone: jpeg))
        try check(try receipt(["kind": "video", "format": "mp4", "byteCount": videoBytes])
            .matches(id: 4, sequence: 7, standalone: mp4))
        let shortReceipt: [String: Any] = ["kind": "video", "format": "mp4", "byteCount": videoBytes, "profile": "sight"]
        try check(try receipt(shortReceipt).matches(id: 4, sequence: 7, standalone: sight))
        try check(try !receipt(shortReceipt).matches(id: 4, sequence: 7, standalone: mp4))
        try check(try !receipt(["kind": "video", "format": "mp4", "byteCount": videoBytes])
            .matches(id: 4, sequence: 7, standalone: sight))
        let conflatedNoteVideo = try receipt(shortReceipt.merging(["position": 1, "standaloneRevision": NSNull()],
            uniquingKeysWith: { _, new in new }))
        try check(!conflatedNoteVideo.matches(id: 4, sequence: 7, position: 1, kind: .video))
        let conflatedNoteVoice = try receipt(["kind": "voice", "format": "silk", "byteCount": voiceBytes,
            "profile": "sight", "attachmentBlock": 0, "standaloneRevision": NSNull()])
        try check(!conflatedNoteVoice.matches(id: 4, sequence: 7, attachmentBlock: 0, kind: .voice, advertisedBytes: voiceBytes))
        try check(try receipt(["kind": "file", "format": "file", "byteCount": fileBytes])
            .matches(id: 4, sequence: 7, standalone: opaque))
        try check(try receipt(["kind": "voice", "format": "silk", "byteCount": voiceBytes])
            .matches(id: 4, sequence: 7, standalone: silk))
        try check(try !receipt(["kind": "voice", "format": "silk", "byteCount": voiceBytes, "attachmentBlock": 0])
            .matches(id: 4, sequence: 7, standalone: silk))
        try check(try !receipt(["kind": "file", "format": "file", "byteCount": fileBytes, "position": 1])
            .matches(id: 4, sequence: 7, standalone: opaque))
        for wrong: [String: Any] in [
            ["id": 0], ["id": 5], ["sequence": 0], ["sequence": 8], ["standaloneRevision": NSNull()],
            ["standaloneRevision": String(repeating: "0", count: 64)], ["byteCount": imageBytes - 1],
            ["kind": "video"], ["format": "jpg"], ["position": 1], ["attachmentBlock": 0],
        ] {
            try check(try !receipt(wrong).matches(id: 4, sequence: 7, standalone: jpeg))
        }
        let conflated = try receipt(["position": 1])
        try check(!conflated.matches(id: 4, sequence: 7, position: 1, kind: .image))
        let conflatedFile = try receipt(["kind": "file", "format": "file", "attachmentBlock": 0])
        try check(!conflatedFile.matches(id: 4, sequence: 7, attachmentBlock: 0, kind: .file,
                                        advertisedBytes: imageBytes))
    }

    private static func verifyBatchDeleteSyncConfirmation(_ folder: URL) throws {
        typealias Batch = CloudFavoriteDeleteBatch
        typealias Receipt = CloudFavoriteReceipt
        let base = [item(id: 71, seq: 6), item(id: 72, seq: 8), item(id: 73, seq: 2)]
        let targets = base.map(Batch.Target.init)
        let exhausted = item(id: 75, seq: UInt32.max)
        let account = "fixture-batch-delete-sync"
        let cache = CloudFavoritesCache(account: account, directory: folder)
        let other = CloudFavoritesCache(account: account + "-other", directory: folder)
        func key(_ n: UInt8) -> String { Data([n]).base64EncodedString() }
        func deleted(_ id: UInt32, _ seq: UInt32, marker: Bool? = true) -> CloudFavorite {
            var row = item(id: id, seq: seq, deleted: true)
            row.syncDeletion = marker
            return row
        }
        let first = try cache.apply(.init(key: key(1), more: false, changes: base + [exhausted]), against: cache.load())
        try check(!first.canBatchDelete(.init(exhausted)))
        let impossible = Batch(account: account, targets: [targets[0], .init(exhausted)])!
        do {
            _ = try cache.begin(.deleteBatch(impossible))
            preconditionFailure("A newly reviewed batch cannot include an exhausted sequence")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let legacyMax = CloudFavoritesCache.Review(operation: UUID(), kind: "delete_batch", target: nil,
                                                   deleteTargets: impossible.targets)
        try check(legacyMax.valid && legacyMax.batchDeleteSyncTargets == nil)
        try check(cache.load() == first)
        let command = CloudFavoriteCommand.deleteBatch(Batch(account: account, targets: targets)!)
        let review = try cache.begin(command)
        try check(review.verifiesBatchDeletion == true && review.batchDeleteAcknowledgedIDs == nil &&
                  review.batchDeleteSyncTargets == targets)
        let pending = try cache.load()
        try check(pending.confirmedBatchDeletionIDs(targets).isEmpty)
        for invalid: [UInt32] in [[], [0], [71, 71], [73, 71], [71, 75]] {
            var forged = review
            forged.batchDeleteAcknowledgedIDs = invalid
            try check(!forged.valid && forged.batchDeleteSyncTargets == nil)
        }
        let result: [Batch.DeletionResult] = [.init(id: 71, deleted: true), .init(id: 72, deleted: false), .init(id: 73, deleted: true)]
        let receipt = Receipt(outcome: .accepted, id: nil, deleteResults: result)
        let reversed = Receipt(outcome: .accepted, id: nil, deleteResults: Array(result.reversed()))
        let extra = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":71,"deleted":true},{"id":72,"deleted":false},{"id":73,"deleted":true}],"noteSaveIssue":null}"#.utf8))
        for invalid in [
            reversed, extra, Receipt(outcome: .accepted, id: 71, deleteResults: result),
            .init(outcome: .needsReview, id: nil, deleteResults: result),
            .init(outcome: .accepted, id: nil, deleteResults: result.map { .init(id: $0.id, deleted: false) }),
            .init(outcome: .accepted, id: nil, deleteResults: Array(result.prefix(2)))
        ] {
            do {
                try cache.recordBatchDeleteAcknowledgement(review, receipt: invalid)
                preconditionFailure("No malformed or nonpositive receipt may narrow the proof scope")
            } catch CloudFavoritesCache.Issue.invalidPage {}
            try check(cache.load() == pending)
        }
        do {
            try other.recordBatchDeleteAcknowledgement(review, receipt: receipt)
            preconditionFailure("The durable batch proof must not cross accounts")
        } catch CloudFavoritesCache.Issue.changed {}
        do {
            try cache.finish(review, receipt: receipt)
            preconditionFailure("A positive batch receipt is not a confirmed sync deletion")
        } catch CloudFavoritesCache.Issue.changed {}

        try cache.recordBatchDeleteAcknowledgement(review, receipt: receipt)
        let stamped = try cache.load()
        let accepted = stamped.pending!
        let affirmative = [targets[0], targets[2]]
        try check(accepted.batchDeleteAcknowledgedIDs == [71, 73] && accepted.batchDeleteSyncTargets == affirmative)
        try check(stamped.key == pending.key && stamped.updated == pending.updated && stamped.more == pending.more &&
                  stamped.records == pending.records && stamped.batchDeleteWatermarks == nil)
        try cache.recordBatchDeleteAcknowledgement(accepted, receipt: receipt)
        do {
            try cache.recordBatchDeleteAcknowledgement(accepted, receipt: .init(outcome: .accepted, id: nil,
                deleteResults: [.init(id: 71, deleted: false), .init(id: 72, deleted: true), .init(id: 73, deleted: true)]))
            preconditionFailure("A competing acknowledgement may not expand or replace the stamped subset")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        do {
            try cache.finish(accepted, receipt: .init(outcome: .notSubmitted, id: nil))
            preconditionFailure("A contradictory late failure cannot discard a confirmed acknowledgement")
        } catch CloudFavoritesCache.Issue.invalidPage {}

        let p1 = try cache.apply(.init(key: key(2), more: true, changes: [
            deleted(71, 7), deleted(73, 3, marker: nil), deleted(90, 12)
        ]), against: stamped)
        let reopened = CloudFavoritesCache(account: account, directory: folder)
        try check(reopened.load() == p1 && p1.pending == accepted && p1.confirmedBatchDeletionIDs(affirmative) == [71])
        let p2 = try reopened.apply(.init(key: key(3), more: true, changes: [item(id: 71, seq: 8)]), against: p1)
        try check(p2.pending == accepted && p2.confirmedBatchDeletionIDs(affirmative).isEmpty)
        let p3 = try reopened.apply(.init(key: key(4), more: true, changes: [deleted(71, 7), deleted(73, 3)]), against: p2)
        try check(p3.pending == accepted && p3.confirmedBatchDeletionIDs(affirmative) == [73])
        let done = try reopened.apply(.init(key: key(5), more: false, changes: [deleted(71, 9)]), against: p3)
        try check(done.pending == nil && done.confirmedBatchDeletionIDs(affirmative) == [71, 73])
        try check(done.batchDeleteWatermarks == [71: 6, 73: 2] && done.records[72] == base[1])
        try check(done.canBatchDelete(targets[1]) && !done.canBatchDelete(targets[0]) && !done.canBatchDelete(targets[2]))
        try check(reopened.load() == done && done.key == key(5) && !done.more)

        // First unacknowledged run: a proof for only one row cannot resolve
        // all original targets, even if the receipt never comes back.
        let unknownAccount = account + "-unknown"
        let unknown = CloudFavoritesCache(account: unknownAccount, directory: folder)
        _ = try unknown.apply(.init(key: key(1), more: false, changes: base), against: unknown.load())
        let noAck = try unknown.begin(.deleteBatch(Batch(account: unknownAccount, targets: targets)!))
        let unknownP1 = try unknown.apply(.init(key: key(2), more: false, changes: [deleted(71, 7)]), against: unknown.load())
        try check(unknownP1.pending == noAck && unknownP1.confirmedBatchDeletionIDs(targets) == [71])
        let unknownP2 = try unknown.apply(.init(key: key(3), more: true, changes: [deleted(72, 8), deleted(73, 3)]),
                                         against: unknownP1)
        try check(unknownP2.pending == noAck && unknownP2.confirmedBatchDeletionIDs(targets) == [71, 73])
        let unknownDone = try unknown.apply(.init(key: key(4), more: false, changes: [deleted(72, 9)]), against: unknownP2)
        try check(unknownDone.pending == nil && unknownDone.batchDeleteWatermarks == [71: 6, 72: 8, 73: 2])

        // If scope is narrowed after an earlier proof, the cached tombstone
        // and an unmarked detail alone still do not release the new scope.
        let cachedAccount = account + "-cached-proof"
        let onlyCached = CloudFavoritesCache(account: cachedAccount, directory: folder)
        _ = try onlyCached.apply(.init(key: key(1), more: false, changes: base), against: onlyCached.load())
        let beforeAck = try onlyCached.begin(.deleteBatch(Batch(account: cachedAccount, targets: targets)!))
        _ = try onlyCached.apply(.init(key: key(2), more: false, changes: [deleted(71, 7)]), against: onlyCached.load())
        try onlyCached.recordBatchDeleteAcknowledgement(beforeAck, receipt: .init(outcome: .accepted, id: nil,
            deleteResults: [.init(id: 71, deleted: true), .init(id: 72, deleted: false), .init(id: 73, deleted: false)]))
        let scopeNarrowed = try onlyCached.load()
        let noProof = try onlyCached.apply(.init(key: key(3), more: false, changes: [
            deleted(71, 7, marker: nil), deleted(72, 9)
        ]), against: scopeNarrowed)
        try check(noProof.pending == scopeNarrowed.pending && noProof.confirmedBatchDeletionIDs([targets[0]]) == [71])
        let observed = try onlyCached.apply(.init(key: key(4), more: false, changes: [deleted(71, 7)]), against: noProof)
        try check(observed.pending == nil && observed.batchDeleteWatermarks == [71: 6])

        let legacyDirectory = folder.appendingPathComponent("legacy-batch-delete-sync", isDirectory: true)
        let legacy = CloudFavoritesCache(account: account + "-legacy", directory: legacyDirectory)
        var initialLegacy = try legacy.apply(.init(key: key(1), more: false, changes: base), against: legacy.load())
        let old = CloudFavoritesCache.Review(operation: UUID(), kind: "delete_batch", target: nil, deleteTargets: targets)
        initialLegacy.pending = old
        let files = try FileManager.default.contentsOfDirectory(at: legacyDirectory, includingPropertiesForKeys: nil)
        try check(files.count == 1)
        try JSONEncoder().encode(initialLegacy).write(to: files[0], options: .atomic)
        let readLegacy = try legacy.load()
        try check(readLegacy.pending?.verifiesBatchDeletion == nil && readLegacy.pending?.batchDeleteSyncTargets == nil)
        let legacySync = try legacy.apply(.init(key: key(2), more: false, changes: [
            deleted(71, 7), deleted(72, 9), deleted(73, 3)
        ]), against: readLegacy)
        try check(legacySync.pending == old)
        try legacy.finish(old, receipt: reversed)
        try check(legacy.load().pending == nil && legacy.load().batchDeleteWatermarks == [71: 6, 73: 2])
    }

    static func verifyBatchDelete(_ folder: URL) throws {
        typealias Batch = CloudFavoriteDeleteBatch
        typealias Receipt = CloudFavoriteReceipt
        let mine = CloudFavoritesCache(account: "fixture-batch-delete", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-batch-other", directory: folder)
        let empty = try mine.load()
        let items = [item(id: 1, seq: 4), item(id: 2, seq: 8), item(id: 3, seq: 2),
                     item(id: 4, seq: 5, deleted: true), item(id: 5, seq: 0)]
        let started = try mine.apply(.init(key: "AQ==", more: false, changes: items), against: empty)
        let one = Batch.Target(items[0])
        let two = Batch.Target(items[1])
        let three = Batch.Target(items[2])
        let batch = Batch(account: mine.account, targets: [two, one])!
        let all = (1...11).map { Batch.Target(id: UInt32($0), sequence: 1) }
        try check(batch.targets == [one, two])
        try check(Batch(account: mine.account, targets: []) == nil)
        try check(Batch(account: mine.account, targets: [one]) == nil)
        try check(Batch(account: mine.account, targets: [one, one]) == nil)
        try check(Batch(account: mine.account, targets: Array(all.prefix(10))) != nil)
        try check(Batch(account: mine.account, targets: all) == nil)
        try check(Batch(account: mine.account, targets: [one, .init(id: 0, sequence: 1)]) == nil)
        try check(Batch(account: mine.account, targets: [one, .init(items[4])]) == nil)
        try check(!started.canBatchDelete(.init(items[3])))

        let command = CloudFavoriteCommand.deleteBatch(batch)
        let op = UUID()
        let payload = command.payload(operation: op)
        try check(command.scopedAccount == mine.account)
        try check(Set(payload.keys) == ["kind", "operation", "targets"])
        try check(payload["kind"] as? String == "delete_batch")
        try check((payload["targets"] as? [[String: UInt32]]) == [["id": 1, "sequence": 4], ["id": 2, "sequence": 8]])
        do { _ = try other.begin(command); preconditionFailure("cross-account batch") }
        catch CloudFavoritesCache.Issue.changed {}
        for stale in [Batch.Target(id: 1, sequence: 3), Batch.Target(id: 1, sequence: 5),
                      Batch.Target(id: 4, sequence: 5), Batch.Target(id: 6, sequence: 1)] {
            do {
                _ = try mine.begin(.deleteBatch(Batch(account: mine.account, targets: [stale, two])!))
                preconditionFailure("stale, tombstoned or missing target")
            } catch CloudFavoritesCache.Issue.changed {}
        }
        let review = try mine.begin(command)
        let reopened = CloudFavoritesCache(account: mine.account, directory: folder)
        let pending = try reopened.load()
        try check(pending.pending == review && review.target == nil && review.deleteTargets == [one, two])
        try check(try other.load().pending == nil)
        do { _ = try reopened.begin(command); preconditionFailure("must not replay pending") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try reopened.finish(review); preconditionFailure("batch cannot clear without a receipt") }
        catch CloudFavoritesCache.Issue.changed {}

        let yes = Batch.DeletionResult(id: one.id, deleted: true)
        let no = Batch.DeletionResult(id: two.id, deleted: false)
        let wrong = Batch.DeletionResult(id: three.id, deleted: true)
        for invalid in [
            Receipt(outcome: .accepted, id: nil), Receipt(outcome: .accepted, id: nil, deleteResults: [yes]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [yes, yes]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [no, wrong]),
            Receipt(outcome: .accepted, id: one.id, deleteResults: [yes, no]),
            Receipt(outcome: .rejected, id: nil, deleteResults: [yes, no]),
            Receipt(outcome: .notSubmitted, id: nil, deleteResults: []),
        ] {
            do { try reopened.finish(review, receipt: invalid); preconditionFailure("malformed receipt clears journal") }
            catch CloudFavoritesCache.Issue.invalidPage {}
            try check(try reopened.load() == pending)
        }
        do {
            _ = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":1,"deleted":0}]}"#.utf8))
            preconditionFailure("deletion status must be an actual Bool")
        } catch is DecodingError {}
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"deleteResults":[{"id":2,"deleted":false},{"id":1,"deleted":true}]}"#.utf8))
        try check(receipt.deleteResults == [no, yes])
        do {
            try reopened.recordBatchDeleteAcknowledgement(review, receipt: receipt)
            preconditionFailure("Fresh batch acknowledgements must keep the requested order")
        } catch CloudFavoritesCache.Issue.invalidPage {}
        let ordered = Receipt(outcome: .accepted, id: nil, deleteResults: [yes, no])
        try reopened.recordBatchDeleteAcknowledgement(review, receipt: ordered)
        let reviewedAfterAck = try reopened.load().pending!
        try check(reviewedAfterAck.batchDeleteAcknowledgedIDs == [one.id] && reviewedAfterAck.batchDeleteSyncTargets == [one])
        try reopened.acknowledgeUncertainty(reviewedAfterAck)
        let partial = try reopened.load()
        try check(partial.pending == nil && partial.records == started.records && partial.key == started.key)
        try check(partial.batchDeleteWatermarks == [1:4])
        try check(!partial.canBatchDelete(one) && partial.canBatchDelete(two))
        do {
            _ = try reopened.begin(.delete(id: one.id, sequence: one.sequence))
            preconditionFailure("Accepted batch version cannot be replayed through single deletion")
        } catch CloudFavoritesCache.Issue.changed {}
        let previouslyRefused = try reopened.begin(.delete(id: two.id, sequence: two.sequence))
        try reopened.finish(previouslyRefused, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)

        let remaining = Batch(account: mine.account, targets: [three, two])!
        let failed = try reopened.begin(.deleteBatch(remaining))
        try reopened.finish(failed, receipt: .init(outcome: .accepted, id: nil, deleteResults:
            [no, .init(id: three.id, deleted: false)]))
        try check(reopened.load() == partial)
        let notSubmitted = try reopened.begin(.deleteBatch(remaining))
        try reopened.finish(notSubmitted, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)
        let uncertain = try reopened.begin(.deleteBatch(remaining))
        do {
            try reopened.finish(uncertain, receipt: .init(outcome: .needsReview, id: nil))
            preconditionFailure("uncertain must retain exact target versions")
        } catch CloudFavoritesCache.Issue.changed {}
        try check(mine.load().pending?.deleteTargets == remaining.targets)
        try mine.acknowledgeUncertainty(uncertain)
        let acknowledged = try reopened.load()
        try check(acknowledged.pending == nil && acknowledged.batchDeleteWatermarks == [1:4, 2:8, 3:2])
        try check(acknowledged.records == started.records && acknowledged.key == started.key)
        do { _ = try mine.begin(.deleteBatch(remaining)); preconditionFailure("same acknowledged versions must not replay") }
        catch CloudFavoritesCache.Issue.changed {}
        let next = try mine.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 1, seq: 5, deleted: true), item(id: 2, seq: 9), item(id: 3, seq: 3),
        ]), against: acknowledged)
        try check(!next.favorites.contains(where: { $0.id == one.id }))
        try check(next.canBatchDelete(.init(id: 2, sequence: 9)) && next.canBatchDelete(.init(id: 3, sequence: 3)))
        let newerSingle = try reopened.begin(.delete(id: two.id, sequence: 9))
        try check(newerSingle.singleDeleteTarget == .init(id: two.id, sequence: 9))
        try reopened.finish(newerSingle, receipt: .init(outcome: .notSubmitted, id: nil))
    }

    static func verifyBatchTags(_ folder: URL) throws {
        typealias Batch = CloudFavoriteTagBatch
        typealias Receipt = CloudFavoriteReceipt
        let cache = CloudFavoritesCache(account: "fixture-batch-tags", directory: folder)
        let other = CloudFavoritesCache(account: "fixture-batch-tags-other", directory: folder)
        let initial = try cache.apply(.init(key: "AQ==", more: false, changes: [
            item(id: 1, seq: 5), item(id: 2, seq: 7), item(id: 3, seq: 10),
            item(id: 4, seq: 2, deleted: true), item(id: 5, seq: 0),
        ]), against: cache.load())
        let one = Batch.Target(id: 1, sequence: 5)
        let two = Batch.Target(id: 2, sequence: 7)
        let three = Batch.Target(id: 3, sequence: 10)
        let proposed = "private proposed label"
        let batch = Batch(account: cache.account, targets: [two, one], tags: ["  " + proposed, "e\u{301}", "é", proposed])!
        try check(batch.targets == [one, two] && batch.tags == [proposed, "é"])
        try check(batch.tags[1].utf8.elementsEqual("é".utf8))
        for invalid in [[], ["  "], ["a\tb"], ["a\nb"], ["a,b"], ["a,\u{301}b"], ["a，b"], ["a\u{202e}b"],
                        ["a\u{206a}b"], ["a\u{feff}b"], [String(repeating: "倍", count: 27)], (1...13).map { "tag\($0)" }] {
            try check(Batch.normalizedTags(invalid) == nil)
        }
        try check(Batch.normalizedTags([String(repeating: "a", count: 80)]) != nil)
        try check(Batch(account: cache.account, targets: [one, one], tags: ["a"]) == nil)
        try check(initial.tagIndexTargets(excluding: [], only: [2, 4, 5]) == [.init(id: 2, sequence: 7)])
        try check(initial.tagIndexTargets(excluding: [.init(id: 2, sequence: 7)], only: [2, 4, 5]).isEmpty)
        let command = CloudFavoriteCommand.addTagsBatch(batch)
        let payload = command.payload(operation: UUID())
        try check(Set(payload.keys) == ["kind", "operation", "targets", "tags"])
        try check(payload["kind"] as? String == "add_tags_batch")
        try check(payload["targets"] as? [[String: UInt32]] == [["id": 1, "sequence": 5], ["id": 2, "sequence": 7]])
        try check(payload["tags"] as? [String] == [proposed, "é"])
        do { _ = try other.begin(command); preconditionFailure("cross-account tag batch") }
        catch CloudFavoritesCache.Issue.changed {}
        for stale in [Batch.Target(id: 1, sequence: 4), Batch.Target(id: 1, sequence: 6),
                      Batch.Target(id: 4, sequence: 2), Batch.Target(id: 6, sequence: 1)] {
            do {
                _ = try cache.begin(.addTagsBatch(Batch(account: cache.account, targets: [stale, two], tags: ["a"])!))
                preconditionFailure("a batch cannot target stale, tombstoned or missing rows")
            } catch CloudFavoritesCache.Issue.changed {}
        }
        let review = try cache.begin(command)
        let reopened = CloudFavoritesCache(account: cache.account, directory: folder)
        let pending = try reopened.load()
        let journal = String(decoding: try JSONEncoder().encode(review), as: UTF8.self)
        try check(pending.pending == review && review.tagTargets == [one, two] && review.deleteTargets == nil)
        try check(!journal.contains(proposed) && !journal.contains("tagResults"))
        do { _ = try reopened.begin(command); preconditionFailure("tag batch replay") }
        catch CloudFavoritesCache.Issue.pendingWrite {}
        do { try reopened.finish(review); preconditionFailure("batch tags require receipt or manual review") }
        catch CloudFavoritesCache.Issue.changed {}

        let confirmed = Batch.TagResult(id: 1, status: .confirmed)
        let unchanged = Batch.TagResult(id: 2, status: .unchanged)
        let unknown = Batch.TagResult(id: 2, status: .needsReview)
        let wrong = Batch.TagResult(id: 3, status: .rejected)
        for invalid in [
            Receipt(outcome: .accepted, id: nil), Receipt(outcome: .accepted, id: nil, tagResults: [confirmed]),
            Receipt(outcome: .accepted, id: nil, tagResults: [confirmed, confirmed]),
            Receipt(outcome: .accepted, id: nil, tagResults: [unchanged, wrong]),
            Receipt(outcome: .accepted, id: nil, tagResults: [confirmed, unknown]),
            Receipt(outcome: .accepted, id: one.id, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .accepted, id: nil, deleteResults: [], tagResults: [confirmed, unchanged]),
            Receipt(outcome: .notSubmitted, id: nil, tagResults: []),
            Receipt(outcome: .rejected, id: nil, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .needsReview, id: nil, tagResults: [confirmed, unchanged]),
            Receipt(outcome: .needsReview, id: nil, tagResults: [unknown, wrong]),
        ] {
            do { try reopened.finish(review, receipt: invalid); preconditionFailure("malformed batch tag receipt unlocks") }
            catch CloudFavoritesCache.Issue.invalidPage {}
            try check(reopened.load() == pending)
        }
        let uncertain = Receipt(outcome: .needsReview, id: nil, tagResults: [unknown, confirmed])
        try check(Batch.validUncertainty(uncertain, targets: batch.targets))
        try check(Batch.validUncertainty(.init(outcome: .needsReview, id: nil), targets: batch.targets))
        do { try reopened.finish(review, receipt: uncertain); preconditionFailure("uncertain may report known statuses but remain pending") }
        catch CloudFavoritesCache.Issue.changed {}
        try check(reopened.load() == pending)
        let positive = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"tagResults":[{"id":2,"status":"unchanged"},{"id":1,"status":"confirmed"}]}"#.utf8))
        try check(positive.tagResults == [unchanged, confirmed])
        do {
            _ = try JSONDecoder().decode(Receipt.self, from: Data(#"{"outcome":"accepted","id":null,"tagResults":[{"id":2,"status":"probably"}]}"#.utf8))
            preconditionFailure("unknown tag status must not convert to success")
        } catch is DecodingError {}
        try reopened.finish(review, receipt: positive)
        let partial = try reopened.load()
        try check(partial.pending == nil && partial.records == initial.records && partial.key == initial.key)
        try check(partial.batchTagWatermarks == [1:5] && partial.batchDeleteWatermarks == nil)
        try check(!partial.canBatchTag(one) && partial.canBatchTag(two) && partial.canBatchDelete(one))
        let remaining = CloudFavoriteCommand.addTagsBatch(Batch(account: cache.account, targets: [two, three], tags: ["fresh"])!)
        let noWrite = try reopened.begin(remaining)
        try reopened.finish(noWrite, receipt: .init(outcome: .notSubmitted, id: nil))
        try check(reopened.load() == partial)
        let unresolved = try reopened.begin(remaining)
        try cache.acknowledgeUncertainty(unresolved)
        let acknowledged = try reopened.load()
        try check(acknowledged.pending == nil && acknowledged.batchTagWatermarks == [1:5, 2:7, 3:10])
        try check(acknowledged.records == initial.records && acknowledged.key == initial.key)
        do { _ = try reopened.begin(remaining); preconditionFailure("acknowledged uncertain tag versions cannot replay") }
        catch CloudFavoritesCache.Issue.changed {}
        let refreshed = try reopened.apply(.init(key: "Ag==", more: false, changes: [
            item(id: 2, seq: 8), item(id: 3, seq: 11),
        ]), against: acknowledged)
        try check(refreshed.canBatchTag(.init(id: 2, sequence: 8)) && refreshed.canBatchTag(.init(id: 3, sequence: 11)))
    }

    static func item(id: UInt32, seq: UInt32, deleted: Bool = false, note: String = "hello") -> CloudFavorite {
        .init(id: id, sequence: seq, type: 1, updated: 1, deleted: deleted,
              title: "", preview: deleted ? "" : note)
    }

    static func check(_ value: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        let okay = try value()
        precondition(okay, "Unexpected result", line: line)
    }
}
