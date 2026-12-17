import Foundation
import SQLite3
import TubeGuideDomain

/// Low-level SQLite3 connection handle owned exclusively by `SQLiteDatabaseStore`.
///
/// Marked `@unchecked Sendable` only so `SQLiteDatabaseStore` (an `actor`) can safely
/// hold and release it in `deinit`. All accesses occur strictly inside the owning actor
/// (or synchronously during initialization before the actor is published).
internal final class SQLiteConnection: @unchecked Sendable {
    internal let pointer: OpaquePointer
    internal private(set) var transactionDepth: Int = 0

    internal static var transientDestructor: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    internal init(path: String) throws {
        var rawDB: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &rawDB, flags, nil)
        guard rc == SQLITE_OK, let openedDB = rawDB else {
            let message = rawDB.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite open error"
            if let openedDB = rawDB {
                sqlite3_close_v2(openedDB)
            }
            throw DomainError.persistenceError("Failed to open SQLite database at \(path) (code \(rc)): \(message)")
        }
        self.pointer = openedDB
    }

    deinit {
        sqlite3_close_v2(pointer)
    }

    internal var lastErrorMessage: String {
        String(cString: sqlite3_errmsg(pointer))
    }

    internal var lastErrorCode: Int32 {
        sqlite3_errcode(pointer)
    }

    internal static func isCorruptionResultCode(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    internal var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(pointer)
    }

    internal func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(pointer, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message: String
            if let errorPointer {
                message = String(cString: errorPointer)
                sqlite3_free(errorPointer)
            } else {
                message = lastErrorMessage
            }
            throw DomainError.persistenceError("SQLite execution failed (code \(rc)): \(message)")
        }
    }

    internal func prepare(_ sql: String) throws -> SQLiteStatement {
        var rawStmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(pointer, sql, -1, &rawStmt, nil)
        guard rc == SQLITE_OK, let stmt = rawStmt else {
            throw DomainError.persistenceError("SQLite prepare failed (code \(rc)): \(lastErrorMessage) [SQL: \(sql)]")
        }
        return SQLiteStatement(pointer: stmt, connection: self)
    }

    internal func queryScalarString(_ sql: String) throws -> String? {
        let stmt = try prepare(sql)
        guard try stmt.step() else { return nil }
        return stmt.columnOptionalString(0)
    }

    internal func queryScalarInt(_ sql: String) throws -> Int? {
        let stmt = try prepare(sql)
        guard try stmt.step() else { return nil }
        return stmt.columnOptionalInt(0)
    }

    internal func inTransaction<T>(_ body: () throws -> T) throws -> T {
        let isOuter = transactionDepth == 0
        let savepointName = "tg_sp_\(transactionDepth)"

        if isOuter {
            try execute("BEGIN IMMEDIATE TRANSACTION;")
        } else {
            try execute("SAVEPOINT \(savepointName);")
        }
        transactionDepth += 1
        defer {
            transactionDepth -= 1
        }

        do {
            let result = try body()
            if isOuter {
                try execute("COMMIT TRANSACTION;")
            } else {
                try execute("RELEASE SAVEPOINT \(savepointName);")
            }
            return result
        } catch {
            if isOuter {
                try? execute("ROLLBACK TRANSACTION;")
            } else {
                try? execute("ROLLBACK TO SAVEPOINT \(savepointName);")
                try? execute("RELEASE SAVEPOINT \(savepointName);")
            }
            throw error
        }
    }
}

/// Safe RAII wrapper around a compiled `sqlite3_stmt`.
internal final class SQLiteStatement {
    private let pointer: OpaquePointer
    private let connection: SQLiteConnection

    internal init(pointer: OpaquePointer, connection: SQLiteConnection) {
        self.pointer = pointer
        self.connection = connection
    }

    deinit {
        sqlite3_finalize(pointer)
    }

    // MARK: - Binding (1-based index)

    internal func bindText(_ value: String?, at index: Int32) throws {
        let rc: Int32
        if let value {
            let bytes = Array(value.utf8)
            rc = bytes.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    return sqlite3_bind_text(
                        pointer,
                        index,
                        UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self),
                        Int32(buffer.count),
                        SQLiteConnection.transientDestructor
                    )
                } else {
                    return sqlite3_bind_text(pointer, index, "", 0, SQLiteConnection.transientDestructor)
                }
            }
        } else {
            rc = sqlite3_bind_null(pointer, index)
        }
        try checkBindResult(rc, index: index)
    }

    internal func bindInt(_ value: Int?, at index: Int32) throws {
        let rc: Int32
        if let value {
            rc = sqlite3_bind_int64(pointer, index, Int64(value))
        } else {
            rc = sqlite3_bind_null(pointer, index)
        }
        try checkBindResult(rc, index: index)
    }

    internal func bindInt64(_ value: Int64?, at index: Int32) throws {
        let rc: Int32
        if let value {
            rc = sqlite3_bind_int64(pointer, index, value)
        } else {
            rc = sqlite3_bind_null(pointer, index)
        }
        try checkBindResult(rc, index: index)
    }

    internal func bindBool(_ value: Bool, at index: Int32) throws {
        let rc = sqlite3_bind_int64(pointer, index, value ? 1 : 0)
        try checkBindResult(rc, index: index)
    }

    internal func bindDouble(_ value: Double?, at index: Int32) throws {
        let rc: Int32
        if let value {
            rc = sqlite3_bind_double(pointer, index, value)
        } else {
            rc = sqlite3_bind_null(pointer, index)
        }
        try checkBindResult(rc, index: index)
    }

    private func checkBindResult(_ rc: Int32, index: Int32) throws {
        guard rc == SQLITE_OK else {
            throw DomainError.persistenceError("SQLite bind failed at parameter \(index) (code \(rc)): \(connection.lastErrorMessage)")
        }
    }

    // MARK: - Execution

    /// Steps the statement. Returns `true` when a row is available (`SQLITE_ROW`),
    /// `false` when execution finished (`SQLITE_DONE`), and throws on any error.
    @discardableResult
    internal func step() throws -> Bool {
        let rc = sqlite3_step(pointer)
        switch rc {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw DomainError.persistenceError("SQLite step failed (code \(rc)): \(connection.lastErrorMessage)")
        }
    }

    internal func stepDone() throws {
        let rc = sqlite3_step(pointer)
        guard rc == SQLITE_DONE else {
            throw DomainError.persistenceError("SQLite step failed (code \(rc)): \(connection.lastErrorMessage)")
        }
    }

    internal func reset() throws {
        let rcReset = sqlite3_reset(pointer)
        guard rcReset == SQLITE_OK else {
            throw DomainError.persistenceError("SQLite reset failed (code \(rcReset)): \(connection.lastErrorMessage)")
        }
        let rcClear = sqlite3_clear_bindings(pointer)
        guard rcClear == SQLITE_OK else {
            throw DomainError.persistenceError("SQLite clear bindings failed (code \(rcClear)): \(connection.lastErrorMessage)")
        }
    }

    // MARK: - Column Reading (0-based index)

    internal func columnString(_ index: Int32) -> String {
        columnOptionalString(index) ?? ""
    }

    internal func columnOptionalString(_ index: Int32) -> String? {
        guard sqlite3_column_type(pointer, index) != SQLITE_NULL,
              let rawPointer = sqlite3_column_text(pointer, index) else {
            return nil
        }
        let length = Int(sqlite3_column_bytes(pointer, index))
        let buffer = UnsafeBufferPointer(start: rawPointer, count: length)
        return String(decoding: buffer, as: UTF8.self)
    }

    internal func columnInt(_ index: Int32) -> Int {
        Int(sqlite3_column_int64(pointer, index))
    }

    internal func columnOptionalInt(_ index: Int32) -> Int? {
        guard sqlite3_column_type(pointer, index) != SQLITE_NULL else {
            return nil
        }
        return Int(sqlite3_column_int64(pointer, index))
    }

    internal func columnInt64(_ index: Int32) -> Int64 {
        sqlite3_column_int64(pointer, index)
    }

    internal func columnBool(_ index: Int32) -> Bool {
        sqlite3_column_int64(pointer, index) != 0
    }

    internal func columnDouble(_ index: Int32) -> Double {
        sqlite3_column_double(pointer, index)
    }
}

// MARK: - JSON Column Helpers

internal enum PersistenceJSONCodec {
    internal static func encodeStringArray(_ values: [String], using encoder: JSONEncoder? = nil) throws -> String {
        if values.isEmpty {
            return "[]"
        }
        let activeEncoder = encoder ?? JSONEncoder()
        do {
            let data = try activeEncoder.encode(values)
            guard let string = String(data: data, encoding: .utf8) else {
                throw DomainError.persistenceError("Failed to convert JSON array data to UTF-8 string.")
            }
            return string
        } catch let error as DomainError {
            throw error
        } catch {
            throw DomainError.persistenceError("Failed to encode string array JSON: \(error.localizedDescription)")
        }
    }

    internal static func decodeStringArray(_ json: String, using decoder: JSONDecoder? = nil) throws -> [String] {
        if json == "[]" {
            return []
        }
        guard let data = json.data(using: .utf8) else {
            throw DomainError.decodingError("Invalid UTF-8 JSON string for string array.")
        }
        let activeDecoder = decoder ?? JSONDecoder()
        do {
            return try activeDecoder.decode([String].self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode string array JSON: \(error.localizedDescription)")
        }
    }
}
