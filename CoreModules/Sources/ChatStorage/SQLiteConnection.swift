import ChatCore
import Darwin
import Foundation
import SQLite3

public final class SQLiteConnection {
    private let handle: OpaquePointer

    public init(_ path: String, create: Bool) throws {
        var pointer: OpaquePointer?
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        if create { flags |= SQLITE_OPEN_CREATE }
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
        #endif
        let result = sqlite3_open_v2(path, &pointer, flags, nil)
        guard let pointer else { throw InboxError.invalidSnapshot }
        guard result == SQLITE_OK else {
            let error = Self.error(result, pointer)
            sqlite3_close(pointer)
            throw error
        }
        handle = pointer
        try check(sqlite3_busy_timeout(handle, 1_000))
        try exec("PRAGMA trusted_schema=OFF; PRAGMA synchronous=FULL;")
    }

    deinit { sqlite3_close(handle) }

    private static func error(_ code: Int32, _ handle: OpaquePointer) -> InboxError {
        let errno = sqlite3_system_errno(handle)
        return code & 0xff == SQLITE_FULL || (code & 0xff == SQLITE_IOERR && (errno == ENOSPC || errno == EDQUOT))
            || (code & 0xff == SQLITE_CANTOPEN && (errno == ENOSPC || errno == EDQUOT))
            ? .noSpace : .invalidSnapshot
    }

    func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Self.error(code, handle) }
    }

    public func exec(_ sql: String) throws { try check(sqlite3_exec(handle, sql, nil, nil, nil)) }

    public func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { throw InboxError.invalidSnapshot }
        return SQLiteStatement(handle: statement, database: self)
    }

    public func transaction<T>(writing: Bool, _ body: () throws -> T) throws -> T {
        try exec(writing ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

}

public final class SQLiteStatement {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let handle: OpaquePointer
    private let database: SQLiteConnection

    init(handle: OpaquePointer, database: SQLiteConnection) {
        self.handle = handle
        self.database = database
    }

    deinit { sqlite3_finalize(handle) }

    public func reset() throws {
        try database.check(sqlite3_reset(handle))
        try database.check(sqlite3_clear_bindings(handle))
    }

    public func step() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let failure: try database.check(failure); return false
        }
    }

    public func finish() throws {
        guard try !step() else { throw InboxError.invalidSnapshot }
        try reset()
    }

    public func bind(_ value: Int64, _ index: Int32) throws {
        try database.check(sqlite3_bind_int64(handle, index, value))
    }

    public func bind(_ value: String, _ index: Int32) throws {
        guard let count = Int32(exactly: value.utf8.count) else { throw InboxError.invalidSnapshot }
        try value.withCString { try database.check(sqlite3_bind_text(handle, index, $0, count, Self.transient)) }
    }

    public func bind(_ value: Data, _ index: Int32) throws {
        guard let count = Int32(exactly: value.count) else { throw InboxError.invalidSnapshot }
        if count == 0 { try database.check(sqlite3_bind_zeroblob(handle, index, 0)); return }
        try value.withUnsafeBytes { try database.check(sqlite3_bind_blob(handle, index, $0.baseAddress, count, Self.transient)) }
    }

    public func bind(_ value: Double, _ index: Int32) throws {
        try database.check(sqlite3_bind_double(handle, index, value))
    }
    public func isNull(_ column: Int32) -> Bool { sqlite3_column_type(handle, column) == SQLITE_NULL }

    public func int(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }

    public func double(_ column: Int32) -> Double { sqlite3_column_double(handle, column) }

    public func text(_ column: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(handle, column),
              let text = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(handle, column))),
                                encoding: .utf8) else { throw InboxError.invalidSnapshot }
        return text
    }

    public func blob(_ column: Int32) throws -> Data {
        let count = Int(sqlite3_column_bytes(handle, column))
        guard sqlite3_column_type(handle, column) == SQLITE_BLOB else { throw InboxError.invalidSnapshot }
        if count == 0 { return Data() }
        guard let bytes = sqlite3_column_blob(handle, column) else { throw InboxError.invalidSnapshot }
        return Data(bytes: bytes, count: count)
    }
}
