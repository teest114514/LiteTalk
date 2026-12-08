import ChatCore
import Darwin
import Foundation
import SQLite3

/// A rebuildable, per-account index kept with the disposable media files.
/// Receipts and payload hashes are deliberately not read from this database.
public struct MediaCacheIndex {
    public static let directoryName = ".cache-index-v1"

    public struct Entry {
        public let slot: String
        public let bytes: UInt64
        public let verified: Date
        public let accessed: Date

        public init(slot: String, bytes: UInt64, verified: Date, accessed: Date) {
            self.slot = slot
            self.bytes = bytes
            self.verified = verified
            self.accessed = accessed
        }
    }

    private let db: SQLiteConnection
    private let maximumBytes: UInt64

    private static func resolvedFile(in directory: URL) -> String? {
        // The sandbox path may contain the system /var symlink. Resolve the
        // verified directory, not the database leaf (opened with NOFOLLOW).
        var info = stat()
        guard directory.path.withCString({ lstat($0, &info) }) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              let resolved = directory.path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved) + "/media.sqlite3"
    }

    public init(directory: URL, maximumBytes: UInt64) throws {
        self.maximumBytes = maximumBytes
        guard let path = Self.resolvedFile(in: directory) else { throw InboxError.invalidSnapshot }
        db = try SQLiteConnection(path, create: true)
        try db.exec("""
            CREATE TABLE IF NOT EXISTS media_entries (
                slot TEXT PRIMARY KEY, bytes INTEGER NOT NULL CHECK(bytes>0),
                verified REAL NOT NULL, accessed REAL NOT NULL
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS media_lru ON media_entries(accessed,slot);
            """)
    }

    public static func isCorrupt(directory: URL) -> Bool {
        guard let path = resolvedFile(in: directory) else { return false }
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(handle) }
        let result = opened == SQLITE_OK ? sqlite3_exec(handle, "SELECT name FROM sqlite_master LIMIT 1", nil, nil, nil) : opened
        return (result & 0xff) == SQLITE_CORRUPT || (result & 0xff) == SQLITE_NOTADB
    }

    public static func validSlot(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 129 && bytes[64] == 45 && bytes.enumerated().allSatisfy { index, byte in
            index == 64 || (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    public func entries() throws -> [Entry] {
        let query = try db.prepare("SELECT slot,bytes,verified,accessed FROM media_entries ORDER BY accessed,slot")
        var rows: [Entry] = []
        while try query.step() {
            let slot = try query.text(0), verified = query.double(2), accessed = query.double(3)
            guard rows.count < 1024, Self.validSlot(slot), let bytes = UInt64(exactly: query.int(1)),
                  (1...maximumBytes).contains(bytes), verified.isFinite, accessed.isFinite,
                  verified <= accessed else { throw InboxError.invalidSnapshot }
            rows.append(.init(slot: slot, bytes: bytes, verified: Date(timeIntervalSince1970: verified),
                              accessed: Date(timeIntervalSince1970: accessed)))
        }
        return rows
    }

    private func upsert() throws -> SQLiteStatement {
        try db.prepare("""
            INSERT INTO media_entries(slot,bytes,verified,accessed) VALUES(?,?,?,?)
            ON CONFLICT(slot) DO UPDATE SET bytes=excluded.bytes,verified=excluded.verified,accessed=excluded.accessed
            WHERE verified<>excluded.verified OR bytes<>excluded.bytes OR accessed<=excluded.accessed-30
            """)
    }

    private func insert(_ row: Entry, with statement: SQLiteStatement) throws {
        try statement.bind(row.slot, 1); try statement.bind(Int64(row.bytes), 2)
        try statement.bind(row.verified.timeIntervalSince1970, 3)
        try statement.bind(row.accessed.timeIntervalSince1970, 4); try statement.finish()
    }

    public func put(_ row: Entry) throws { try insert(row, with: upsert()) }

    public func replace(with rows: [Entry]) throws {
        try db.transaction(writing: true) {
            try db.exec("DELETE FROM media_entries")
            let statement = try upsert()
            for row in rows { try insert(row, with: statement) }
        }
    }

    public func remove(_ slots: [String]) throws {
        guard !slots.isEmpty else { return }
        try db.transaction(writing: true) {
            let statement = try db.prepare("DELETE FROM media_entries WHERE slot=?")
            for slot in slots { try statement.bind(slot, 1); try statement.finish() }
        }
    }
}
