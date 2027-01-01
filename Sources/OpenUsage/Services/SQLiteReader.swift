import Foundation
import SQLite3

/// A synchronous, scan-local read connection. Neither handles nor statements cross an actor boundary.
/// The caller constructs its result inside the closure, so retrying a WAL open cannot publish partial rows.
final class SQLiteReader {
    private struct Failure: Error {
        let code: Int32
        let message: String
    }

    private let db: OpaquePointer
    private var deadline = ContinuousClock.now.advanced(by: .seconds(5))

    static func read<Result>(path: String, _ body: (SQLiteReader) throws -> Result) throws -> Result {
        try Task.checkCancellation()
        let path = expandHome(path)
        do {
            do {
                return try body(SQLiteReader(path: path, mode: SQLITE_OPEN_READONLY))
            } catch let error as Failure where [SQLITE_CANTOPEN, SQLITE_READONLY, SQLITE_IOERR].contains(error.code) {
                // A WAL without a usable -shm may require sidecar setup. Never pass SQLITE_OPEN_CREATE.
                try Task.checkCancellation()
                return try body(SQLiteReader(path: path, mode: SQLITE_OPEN_READWRITE))
            }
        } catch let error as Failure {
            throw SQLiteError.queryFailed(error.message)
        }
    }

    private init(path: String, mode: Int32) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path, &handle, mode, nil)
        guard status == SQLITE_OK, let handle else {
            let message = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw Failure(code: status, message: message)
        }
        db = handle
        sqlite3_busy_timeout(db, 1000)
        try check(sqlite3_exec(db, "PRAGMA query_only = ON", nil, nil, nil))
        sqlite3_progress_handler(db, 10_000, { context in
            guard let context else { return 1 }
            let reader = Unmanaged<SQLiteReader>.fromOpaque(context).takeUnretainedValue()
            return Task.isCancelled || ContinuousClock.now >= reader.deadline ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit {
        sqlite3_progress_handler(db, 0, nil, nil)
        sqlite3_close_v2(db)
    }

    private func check(_ code: Int32) throws {
        guard code != SQLITE_OK else { return }
        try Task.checkCancellation()
        throw Failure(code: code, message: String(cString: sqlite3_errmsg(db)))
    }

    func prepare(_ sql: String) throws -> Statement {
        try Task.checkCancellation()
        deadline = .now.advanced(by: .seconds(5))
        var pointer: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &pointer, nil))
        guard let pointer, sqlite3_stmt_readonly(pointer) != 0 else {
            sqlite3_finalize(pointer)
            throw SQLiteError.queryFailed("Expected a read-only SQLite statement.")
        }
        return Statement(reader: self, pointer: pointer)
    }

    final class Statement: SQLiteRow {
        private let reader: SQLiteReader
        private let pointer: OpaquePointer

        fileprivate init(reader: SQLiteReader, pointer: OpaquePointer) {
            self.reader = reader
            self.pointer = pointer
        }

        deinit { sqlite3_finalize(pointer) }

        func bind(_ index: Int) throws {
            try reader.check(sqlite3_reset(pointer))
            try reader.check(sqlite3_bind_int64(pointer, 1, Int64(index)))
        }

        func next() throws -> Bool {
            try Task.checkCancellation()
            reader.deadline = .now.advanced(by: .seconds(5))
            switch sqlite3_step(pointer) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let status:
                try reader.check(status)
                return false
            }
        }

        func integer(_ column: Int32) -> Int { Int(sqlite3_column_int64(pointer, column)) }

        var columnCount: Int { Int(sqlite3_column_count(pointer)) }

        func string(_ column: Int32) -> String? {
            sqlite3_column_type(pointer, column) == SQLITE_TEXT ? text(column) : nil
        }

        func number(_ column: Int32) -> Double? {
            switch sqlite3_column_type(pointer, column) {
            case SQLITE_INTEGER, SQLITE_FLOAT:
                let value = sqlite3_column_double(pointer, column)
                return value.isFinite ? value : nil
            case SQLITE_TEXT: return ProviderParse.number(text(column))
            default: return nil
            }
        }

        func text(_ column: Int32) -> String? {
            guard let value = sqlite3_column_text(pointer, column) else { return nil }
            let count = Int(sqlite3_column_bytes(pointer, column))
            return String(decoding: UnsafeBufferPointer(start: value, count: count), as: UTF8.self)
        }

        func bytes(_ column: Int32) -> [UInt8]? {
            guard sqlite3_column_type(pointer, column) != SQLITE_NULL else { return nil }
            let count = Int(sqlite3_column_bytes(pointer, column))
            guard count > 0 else { return [] }
            guard let value = sqlite3_column_blob(pointer, column) else { return nil }
            return Array(UnsafeRawBufferPointer(start: value, count: count))
        }
    }
}

/// Native provider reads. Keep the existing guarded write path for rotated logins.
struct SystemSQLite: SQLiteRowReading {
    private func readExisting<Result>(
        path: String, _ read: (SQLiteReader) throws -> Result?
    ) throws -> Result? {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: expandHome(path))
        } catch CocoaError.fileReadNoSuchFile { return nil }
        return try SQLiteReader.read(path: path, read)
    }

    func queryValue(path: String, sql: String) throws -> String? {
        try readExisting(path: path) { reader -> String? in
            let statement = try reader.prepare(sql)
            guard try statement.next() else { return nil }
            return statement.text(0)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    func reduceRows<State>(
        path: String, sql: String, into initial: State, _ update: (inout State, SQLiteRow) -> Void
    ) throws -> State? {
        try readExisting(path: path) { reader in
            let statement = try reader.prepare(sql)
            var result = initial
            while try statement.next() { update(&result, statement) }
            return result
        }
    }

    func execute(path: String, sql: String) throws {
        try SQLiteCLIAccessor().execute(path: path, sql: sql)
    }

    func executeCountingChanges(path: String, sql: String) throws -> Int {
        try SQLiteCLIAccessor().executeCountingChanges(path: path, sql: sql)
    }
}
