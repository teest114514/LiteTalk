import Foundation

@MainActor
@main
private enum FavoritesChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = FavoritesLibrary(account: "fixture-one", directory: folder)
        let second = FavoritesLibrary(account: "fixture-two", directory: folder)
        try check(first.items().isEmpty)
        let source = FavoriteSource(thread: "fixture-room@chatroom", message: "42")
        let screenshot = FavoriteContent(kind: .image, title: "", text: "", source: source)
        let note = FavoriteContent(kind: .note, title: "Travel", text: "A train ticket 🚆", source: nil)
        let link = FavoriteContent(kind: .link, title: "", text: "https://example.invalid/a?b=c", source: nil)
        try check(first.add(note))
        try check(first.add(screenshot))
        let revision = first.revision
        try check(!first.add(.init(kind: .file, title: "different display", text: "", source: source)))
        try check(first.revision == revision)
        try check(first.add(link))
        try check(second.items().isEmpty)
        try check(second.add(.init(kind: .text, title: "Second account", text: "private", source: nil)))
        try check(first.items().count == 3)
        try check(second.items().count == 1)

        let rows = try first.items()
        let n = try require(rows.first { $0.content.kind == .note })
        let s = try require(rows.first { $0.content.kind == .image })
        try first.setTags([.init(n), .init(s)], tags: [" Weekend ", "Weekend", "出行"])
        let updated = try first.items()
        let updatedNote = try require(updated.first { $0.id == n.id })
        let updatedImage = try require(updated.first { $0.id == s.id })
        try check(updatedNote.tags == ["Weekend", "出行"])
        do {
            try first.remove([.init(n), .init(updatedImage)])
            preconditionFailure("Stale batch must not partially remove")
        } catch FavoritesLibrary.Issue.stale {}
        try check(first.items() == updated)
        try first.renameTag("Weekend", to: "长周末", targets: [.init(updatedNote), .init(updatedImage)])
        let renamed = try first.items()
        let item = try require(FavoritesLibrary.filtered(renamed, kind: .note, tag: "长周末", query: "TRAIN").first)
        try first.editNote(.init(item), title: "Plan", text: "Book seats")
        let revisedNote = try require(first.items().first { $0.id == n.id })
        try first.togglePinned(.init(revisedNote))
        let restored = FavoritesLibrary(account: "fixture-one", directory: folder)
        let afterPin = try restored.items()
        try check(FavoritesLibrary.filtered(afterPin, kind: nil, tag: nil, query: "").first?.id == n.id)
        try check(afterPin.first { $0.id == n.id }?.content.text == "Book seats")
        let imageTarget = try require(afterPin.first { $0.id == s.id })
        try restored.remove([.init(imageTarget)])
        try check(restored.items().count == 2)
        try check(!FavoriteContent(kind: .link, title: "", text: "https://name:secret@example.invalid/", source: nil).valid)
        try check(!FavoriteContent(kind: .link, title: "", text: "file:///private/data", source: nil).valid)
        try check(!FavoriteContent(kind: .text, title: "", text: String(repeating: "药", count: 16_000), source: nil).valid)
        try check(!FavoriteContent(kind: .voice, title: "", text: "", source: nil).valid)
        try check(!FavoriteContent(kind: .note, title: "", text: "reserved origin", source: source).valid)
        try check(FavoritesLibrary.cleanTags(["a,b"]) == nil)
        try check(FavoritesLibrary.cleanTags((0..<13).map(String.init)) == nil)

        let secondFile = try require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { url in
            (try? String(contentsOf: url, encoding: .utf8).contains("fixture-two")) == true
        })
        let firstFile = try require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0 != secondFile })
        let otherBytes = try Data(contentsOf: secondFile)
        try otherBytes.write(to: firstFile, options: .atomic)
        do {
            _ = try first.add(link)
            preconditionFailure("Mismatched snapshot must not be overwritten")
        } catch FavoritesLibrary.Issue.unavailable {}
        try check(Data(contentsOf: firstFile) == otherBytes)
        print("Favorites checks passed")
    }

    private static func check(_ condition: @autoclosure () throws -> Bool,
                              file: StaticString = #file, line: UInt = #line) throws {
        let succeeded = try condition()
        precondition(succeeded, "Unexpected result", file: file, line: line)
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw FavoritesLibrary.Issue.unavailable }
        return value
    }
}
