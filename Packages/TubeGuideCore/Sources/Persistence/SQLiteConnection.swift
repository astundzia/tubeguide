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
    internal private(set) var isReadOnlyTransaction: Bool = false
    private var preservedErrorCode: Int32?
    private var preservedErrorMessage: String?

    internal static var transientDestructor: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    internal init(path: String) throws {
        var rawDB: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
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
        preservedErrorMessage ?? String(cString: sqlite3_errmsg(pointer))
    }

    internal var lastErrorCode: Int32 {
        preservedErrorCode ?? sqlite3_errcode(pointer)
    }

    internal func clearPreservedError() {
        preservedErrorCode = nil
        preservedErrorMessage = nil
    }

    internal func recordFailure(code: Int32, message: String) {
        preservedErrorCode = code
        preservedErrorMessage = message
    }

    internal static func isCorruptionResultCode(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    internal var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(pointer)
    }

    internal var changes: Int {
        Int(sqlite3_changes(pointer))
    }

    internal func execute(_ sql: String) throws {
        clearPreservedError()
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(pointer, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message: String
            if let errorPointer {
                message = String(cString: errorPointer)
                sqlite3_free(errorPointer)
            } else {
                message = String(cString: sqlite3_errmsg(pointer))
            }
            recordFailure(code: rc, message: message)
            throw DomainError.persistenceError("SQLite execution failed (code \(rc)): \(message)")
        }
    }

    internal func prepare(_ sql: String) throws -> SQLiteStatement {
        clearPreservedError()
        var rawStmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(pointer, sql, -1, &rawStmt, nil)
        guard rc == SQLITE_OK, let stmt = rawStmt else {
            let message = String(cString: sqlite3_errmsg(pointer))
            recordFailure(code: rc, message: message)
            throw DomainError.persistenceError("SQLite prepare failed (code \(rc)): \(message) [SQL: \(sql)]")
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

    internal var isInAutocommitMode: Bool {
        sqlite3_get_autocommit(pointer) != 0
    }

    internal func inTransaction<T>(_ body: () throws -> T) throws -> T {
        if isReadOnlyTransaction {
            throw DomainError.persistenceError(
                "Cannot begin a write transaction inside an active read-only transaction."
            )
        }
        if transactionDepth > 0 && isInAutocommitMode {
            transactionDepth = 0
            isReadOnlyTransaction = false
        }

        let isOuter = transactionDepth == 0
        let savepointName = "tg_sp_\(transactionDepth)"

        if isOuter {
            try execute("BEGIN IMMEDIATE TRANSACTION;")
        } else {
            try execute("SAVEPOINT \(savepointName);")
        }
        transactionDepth += 1
        defer {
            if isInAutocommitMode {
                transactionDepth = 0
                isReadOnlyTransaction = false
            } else if transactionDepth > 0 {
                transactionDepth -= 1
            }
        }

        do {
            let result = try body()
            if isInAutocommitMode {
                throw DomainError.persistenceError(
                    "SQLite transaction was aborted by an automatic rollback before commit."
                )
            }
            if isOuter {
                try execute("COMMIT TRANSACTION;")
            } else {
                try execute("RELEASE SAVEPOINT \(savepointName);")
            }
            return result
        } catch {
            // Preserve the original SQLite error code before ROLLBACK resets sqlite3_errcode
            // to SQLITE_OK (or overwrites it with a rollback error), so callers such as
            // corruption detection in configureAndMigrate can inspect the true failure code.
            let failedCode = lastErrorCode
            let failedMessage = lastErrorMessage
            if !isInAutocommitMode {
                if isOuter {
                    try? execute("ROLLBACK TRANSACTION;")
                } else {
                    try? execute("ROLLBACK TO SAVEPOINT \(savepointName);")
                    if !isInAutocommitMode {
                        try? execute("RELEASE SAVEPOINT \(savepointName);")
                    }
                }
            }
            if isInAutocommitMode {
                transactionDepth = 0
                isReadOnlyTransaction = false
            }
            if failedCode != SQLITE_OK {
                recordFailure(code: failedCode, message: failedMessage)
            } else {
                clearPreservedError()
            }
            throw error
        }
    }

    internal func inReadTransaction<T>(_ body: () throws -> T) throws -> T {
        if transactionDepth > 0 && isInAutocommitMode {
            transactionDepth = 0
            isReadOnlyTransaction = false
        }
        if transactionDepth > 0 {
            return try body()
        }
        try execute("BEGIN DEFERRED TRANSACTION;")
        transactionDepth += 1
        isReadOnlyTransaction = true
        defer {
            if isInAutocommitMode {
                transactionDepth = 0
                isReadOnlyTransaction = false
            } else if transactionDepth > 0 {
                transactionDepth -= 1
                if transactionDepth == 0 {
                    isReadOnlyTransaction = false
                }
            }
        }

        do {
            let result = try body()
            if !isInAutocommitMode {
                try execute("COMMIT TRANSACTION;")
            }
            return result
        } catch {
            let failedCode = lastErrorCode
            let failedMessage = lastErrorMessage
            if !isInAutocommitMode {
                try? execute("ROLLBACK TRANSACTION;")
            }
            if isInAutocommitMode {
                transactionDepth = 0
                isReadOnlyTransaction = false
            }
            if failedCode != SQLITE_OK {
                recordFailure(code: failedCode, message: failedMessage)
            } else {
                clearPreservedError()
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
            var copy = value
            rc = copy.withUTF8 { buffer in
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
            guard value.isFinite else {
                throw DomainError.invalidInput(
                    "SQLite bindDouble rejects non-finite value (\(value)) at parameter \(index)."
                )
            }
            rc = sqlite3_bind_double(pointer, index, value)
        } else {
            rc = sqlite3_bind_null(pointer, index)
        }
        try checkBindResult(rc, index: index)
    }

    private func checkBindResult(_ rc: Int32, index: Int32) throws {
        guard rc == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(connection.pointer))
            connection.recordFailure(code: rc, message: message)
            throw DomainError.persistenceError("SQLite bind failed at parameter \(index) (code \(rc)): \(message)")
        }
    }

    // MARK: - Execution

    /// Steps the statement. Returns `true` when a row is available (`SQLITE_ROW`),
    /// `false` when execution finished (`SQLITE_DONE`), and throws on any error.
    @discardableResult
    internal func step() throws -> Bool {
        connection.clearPreservedError()
        let rc = sqlite3_step(pointer)
        switch rc {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            let message = String(cString: sqlite3_errmsg(connection.pointer))
            connection.recordFailure(code: rc, message: message)
            throw DomainError.persistenceError("SQLite step failed (code \(rc)): \(message)")
        }
    }

    internal func stepDone() throws {
        connection.clearPreservedError()
        let rc = sqlite3_step(pointer)
        guard rc == SQLITE_DONE else {
            let message = String(cString: sqlite3_errmsg(connection.pointer))
            connection.recordFailure(code: rc, message: message)
            throw DomainError.persistenceError("SQLite step failed (code \(rc)): \(message)")
        }
    }

    internal func reset() throws {
        connection.clearPreservedError()
        let rcReset = sqlite3_reset(pointer)
        guard rcReset == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(connection.pointer))
            connection.recordFailure(code: rcReset, message: message)
            throw DomainError.persistenceError("SQLite reset failed (code \(rcReset)): \(message)")
        }
        let rcClear = sqlite3_clear_bindings(pointer)
        guard rcClear == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(connection.pointer))
            connection.recordFailure(code: rcClear, message: message)
            throw DomainError.persistenceError("SQLite clear bindings failed (code \(rcClear)): \(message)")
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

    internal func columnOptionalDouble(_ index: Int32) -> Double? {
        guard sqlite3_column_type(pointer, index) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_double(pointer, index)
    }

    /// Zero-allocation 2-byte fast path for `"[]"` JSON array columns (e.g. `tags_json`,
    /// `discovery_queries`), falling back to `JSONDecoder` only for non-empty arrays.
    internal func columnStringArray(_ index: Int32, using decoder: JSONDecoder? = nil) throws -> [String] {
        guard sqlite3_column_type(pointer, index) != SQLITE_NULL,
              let rawPointer = sqlite3_column_text(pointer, index) else {
            return []
        }
        let length = Int(sqlite3_column_bytes(pointer, index))
        if length == 2 && rawPointer[0] == 0x5B && rawPointer[1] == 0x5D {
            return []
        }
        let data = Data(bytes: rawPointer, count: length)
        return try PersistenceJSONCodec.decodeStringArray(from: data, using: decoder)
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
        let utf8 = json.utf8
        if utf8.count == 2 {
            let first = utf8.startIndex
            let second = utf8.index(after: first)
            if utf8[first] == 0x5B && utf8[second] == 0x5D {
                return []
            }
        }
        guard let data = json.data(using: .utf8) else {
            throw DomainError.decodingError("Invalid UTF-8 JSON string for string array.")
        }
        return try decodeStringArray(from: data, using: decoder)
    }

    internal static func decodeStringArray(from data: Data, using decoder: JSONDecoder? = nil) throws -> [String] {
        if data.count == 2 {
            let first = data.startIndex
            let second = data.index(after: first)
            if data[first] == 0x5B && data[second] == 0x5D {
                return []
            }
        }
        let activeDecoder = decoder ?? JSONDecoder()
        do {
            return try activeDecoder.decode([String].self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode string array JSON: \(error.localizedDescription)")
        }
    }
}
