import Foundation

private final class JournalDisk: InboxPersistence {
    var bytes: Data?
    var denied = false
    func load() throws -> Data? { bytes }
    func save(_ data: Data) throws {
        if denied { throw CocoaError(.fileWriteNoPermission) }
        bytes = data
    }
}

@MainActor
@main
private enum StickerLibraryChecks {
    static func main() throws {
        let disk = JournalDisk()
        let one = "0123456789abcdef0123456789abcdef"
        let two = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let journal = try StickerLibraryJournal(account: "fixture", disk: disk)
        let edit = StickerLibraryEdit.move(one, after: two)
        disk.denied = true
        precondition((try? journal.begin(edit)) == nil && journal.records.isEmpty)
        disk.denied = false
        let order = try journal.begin(edit)
        try journal.finish(order, with: .needsReview)
        let reopened = try StickerLibraryJournal(account: "fixture", disk: disk)
        precondition((try? StickerLibraryJournal(account: "other", disk: disk)) == nil)
        precondition((try? reopened.begin(.remove(one))) == nil, "opposite edit must not replay a pending subject")
        try reopened.finish(order, with: .accepted, result: result(["saved":[one, two]]))
        precondition(reopened.hasPending(edit), "accepted without readback is not resolved")
        try reopened.reconcile(result(["saved":[two, one]]))
        precondition(!reopened.hasPending(edit))
        let save = try reopened.begin(.save(one))
        try reopened.finish(save, with: .rejected)
        precondition(!reopened.hasPending(.save(one)))

        let packEdit = StickerLibraryEdit.pack("free_fixture", added: true)
        let pack = try reopened.begin(packEdit)
        let rows: [[String:Any]] = [["id":"free_fixture","name":"Synthetic","caption":"","eligible":true]]
        try reopened.reconcile(result(["packs":rows,"complete":true,"addedFeed":false]))
        try reopened.reconcile(result(["packs":rows,"complete":false,"addedFeed":true]))
        precondition(reopened.hasPending(packEdit), "catalog and partial membership cannot reconcile")
        let observed = try result(["packs":rows,"addedFeed":true,"complete":true])
        disk.denied = true
        precondition((try? reopened.finish(pack, with: .accepted, result: observed)) == nil)
        precondition(reopened.hasPending(packEdit))
        disk.denied = false
        try reopened.reconcile(observed)
        precondition(reopened.records.isEmpty)
        let invalid = try result(["saved":[one, one]])
        precondition(!invalid.isValid)
        precondition(!StickerLibraryEdit.move(one, after: one).isValid)
        print("Sticker library checks passed: durable admission, restart, scoped complete readback, overlap and write failure.")
    }

    private static func result(_ object: [String:Any]) throws -> StickerLibraryResult {
        try JSONDecoder().decode(StickerLibraryResult.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
