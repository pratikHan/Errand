import Foundation
import SQLite3

/// An error reported by SQLite.
package struct SQLiteError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The extended SQLite result code, such as `SQLITE_CONSTRAINT_PRIMARYKEY`.
    package let code: Int32
    /// SQLite's error message.
    package let message: String

    package var description: String { "SQLite error \(code): \(message)" }

    /// Whether the error is a constraint violation, such as a duplicate primary key.
    package var isConstraintViolation: Bool { code & 0xFF == SQLITE_CONSTRAINT }
}

/// A value bound to, or read from, a SQL statement.
enum SQLiteValue {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// A minimal wrapper around one SQLite connection.
///
/// Not thread-safe: the owner (``WorkStore``, an actor) serializes all access.
final class SQLiteConnection {
    private let handle: OpaquePointer
    private var statements: [String: SQLiteStatement] = [:]
    private var isClosed = false

    /// Opens or creates the database at `path`. Pass `":memory:"` for a private in-memory database.
    init(path: String) throws(SQLiteError) {
        var handle: OpaquePointer?
        // NOMUTEX: the owning actor already serializes access, so SQLite's own locking is redundant.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open database"
            sqlite3_close_v2(handle)
            throw SQLiteError(code: code, message: message)
        }
        self.handle = handle
        sqlite3_extended_result_codes(handle, 1)
    }

    deinit {
        close()
    }

    /// Closes the connection. Every later call throws `SQLITE_MISUSE`.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        statements.removeAll()
        sqlite3_close_v2(handle)
    }

    /// Runs one or more statements that take no parameters.
    func execute(_ sql: String) throws(SQLiteError) {
        try checkOpen()
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    /// Returns a prepared statement for `sql`, reusing a cached one when possible.
    func prepare(_ sql: String) throws(SQLiteError) -> SQLiteStatement {
        try checkOpen()
        if let cached = statements[sql] {
            cached.reset()
            return cached
        }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil))
        guard let statement else { throw SQLiteError(code: SQLITE_MISUSE, message: "empty statement: \(sql)") }
        let prepared = SQLiteStatement(handle: statement, connection: self)
        statements[sql] = prepared
        return prepared
    }

    /// Runs `body` in an immediate transaction. Commits if it returns, rolls back if it throws.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func checkOpen() throws(SQLiteError) {
        guard !isClosed else { throw SQLiteError(code: SQLITE_MISUSE, message: "database is closed") }
    }

    fileprivate func check(_ code: Int32) throws(SQLiteError) {
        guard code == SQLITE_OK || code == SQLITE_DONE || code == SQLITE_ROW else {
            throw SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)))
        }
    }
}

/// A prepared statement. Bind values, then call ``run(_:)`` or ``query(_:row:)``.
final class SQLiteStatement {
    private let handle: OpaquePointer
    private unowned let connection: SQLiteConnection

    fileprivate init(handle: OpaquePointer, connection: SQLiteConnection) {
        self.handle = handle
        self.connection = connection
    }

    deinit {
        sqlite3_finalize(handle)
    }

    fileprivate func reset() {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }

    /// Runs the statement with `values` bound to its parameters, ignoring any rows.
    func run(_ values: SQLiteValue...) throws(SQLiteError) {
        try bind(values)
        defer { reset() }
        while try step() {}
    }

    /// Runs the statement and maps each result row with `row`.
    func query<T>(_ values: SQLiteValue..., row: (SQLiteRow) throws -> T) throws -> [T] {
        try bind(values)
        defer { reset() }
        var results: [T] = []
        while try step() {
            results.append(try row(SQLiteRow(handle: handle)))
        }
        return results
    }

    private func step() throws(SQLiteError) -> Bool {
        let code = sqlite3_step(handle)
        try connection.check(code)
        return code == SQLITE_ROW
    }

    private func bind(_ values: [SQLiteValue]) throws(SQLiteError) {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32 = switch value {
            case .null: sqlite3_bind_null(handle, index)
            case .integer(let int): sqlite3_bind_int64(handle, index, int)
            case .real(let double): sqlite3_bind_double(handle, index, double)
            case .text(let string): sqlite3_bind_text(handle, index, string, -1, sqliteTransient)
            case .blob(let data) where data.isEmpty: sqlite3_bind_zeroblob(handle, index, 0)
            case .blob(let data):
                data.withUnsafeBytes {
                    sqlite3_bind_blob(handle, index, $0.baseAddress, Int32($0.count), sqliteTransient)
                }
            }
            try connection.check(code)
        }
    }
}

/// The current row of a query. Only valid inside the `row` closure of ``SQLiteStatement/query(_:row:)``.
struct SQLiteRow {
    fileprivate let handle: OpaquePointer

    func isNull(_ column: Int32) -> Bool {
        sqlite3_column_type(handle, column) == SQLITE_NULL
    }

    func integer(_ column: Int32) -> Int64 {
        sqlite3_column_int64(handle, column)
    }

    func real(_ column: Int32) -> Double {
        sqlite3_column_double(handle, column)
    }

    func text(_ column: Int32) -> String {
        sqlite3_column_text(handle, column).map { String(cString: $0) } ?? ""
    }

    func blob(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(handle, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(handle, column)))
    }
}

/// Tells SQLite to copy bound text and blobs, because Swift may free them after binding.
private var sqliteTransient: sqlite3_destructor_type {
    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
