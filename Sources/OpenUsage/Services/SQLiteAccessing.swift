import Foundation

protocol SQLiteAccessing: Sendable {
    func queryValue(path: String, sql: String) throws -> String?
    func execute(path: String, sql: String) throws
    /// Runs one write statement and returns how many rows it changed (`changes()` on the same
    /// connection), so a conditional write can tell whether its condition held.
    func executeCountingChanges(path: String, sql: String) throws -> Int
}

extension SQLiteAccessing {
    func executeCountingChanges(path: String, sql: String) throws -> Int {
        throw SQLiteError.queryFailed("This SQLite accessor can't report changed rows.")
    }
}

/// A borrowed view of the current result. Copy any values needed before the next step.
protocol SQLiteRow {
    var columnCount: Int { get }
    func string(_ column: Int32) -> String?
    func number(_ column: Int32) -> Double?
}

protocol SQLiteRowReading: SQLiteAccessing {
    /// Use value state so a failed read (including a WAL retry) cannot leak a partial aggregation.
    /// A missing file returns nil. An empty table returns the initial value.
    func reduceRows<State>(
        path: String, sql: String, into initial: State, _ update: (inout State, SQLiteRow) -> Void
    ) throws -> State?
}

struct SQLiteCLIAccessor: SQLiteAccessing {
    var processRunner: ProcessRunning

    init(processRunner: ProcessRunning = SystemProcessRunner()) {
        self.processRunner = processRunner
    }

    func queryValue(path: String, sql: String) throws -> String? {
        // A normal sqlite3 open can create a missing database. Credential probes must be read-only and
        // side-effect free, so absence returns nil before a process is launched.
        guard try databaseExists(path) else { return nil }
        var result = try run(path: path, sql: sql, mode: .readOnly)
        // A WAL-mode database whose -shm file cannot be opened read-only fails to open under
        // -readonly. Retry with a connection that may set up the WAL sidecars but is still refused any
        // write by `PRAGMA query_only`; a genuine error fails the same way again.
        if !result.succeeded {
            result = try run(path: path, sql: sql, mode: .queryOnly)
        }
        guard result.succeeded else {
            throw SQLiteError.queryFailed(result.stderr)
        }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func execute(path: String, sql: String) throws {
        let result = try run(path: path, sql: sql)
        guard result.succeeded else {
            throw SQLiteError.queryFailed(Self.safeErrorText(result.stderr, sql: sql, exitCode: result.exitCode))
        }
    }

    func executeCountingChanges(path: String, sql: String) throws -> Int {
        let statement = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try run(path: path, sql: statement + "\nSELECT changes();")
        guard result.succeeded else {
            throw SQLiteError.queryFailed(Self.safeErrorText(result.stderr, sql: sql, exitCode: result.exitCode))
        }
        let lastLine = result.stdout.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        guard let count = Int(lastLine.trimmingCharacters(in: .whitespaces)) else {
            throw SQLiteError.queryFailed("sqlite3 did not report how many rows changed.")
        }
        return count
    }

    /// sqlite3 quotes the failing statement in its error output, and a write statement may carry a
    /// credential (Cursor's rotated access token). Keep the message only when it quotes none of the
    /// statement's string literals; otherwise report just the exit status.
    static func safeErrorText(_ stderr: String, sql: String, exitCode: Int32) -> String {
        let literals = sql.split(separator: "'", omittingEmptySubsequences: false)
            .enumerated()
            .filter { $0.offset.isMultiple(of: 2) == false && $0.element.count >= 8 }
            .map { String($0.element) }
        guard literals.allSatisfy({ !stderr.contains($0) }) else {
            return "sqlite3 failed (exit \(exitCode)); its message quoted the statement and was withheld."
        }
        return stderr
    }

    private enum OpenMode {
        case readWrite, readOnly, queryOnly
    }

    private func run(path: String, sql: String, mode: OpenMode = .readWrite) throws -> ProcessResult {
        var arguments = ["-batch", "-noheader"]
        switch mode {
        case .readWrite: break
        case .readOnly: arguments.append("-readonly")
        case .queryOnly: arguments += ["-cmd", "PRAGMA query_only = ON"]
        }
        // The statement goes on stdin, never argv: argv is readable by every local process (`ps`), and
        // a write statement can carry a credential.
        arguments += [
            "-cmd", ".timeout 1000",
            expandHome(path)
        ]
        return try processRunner.run(
            executable: "/usr/bin/sqlite3",
            arguments: arguments,
            environment: [:],
            timeout: 5,
            standardInput: Data((sql.hasSuffix("\n") ? sql : sql + "\n").utf8)
        )
    }

    private func databaseExists(_ path: String) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: expandHome(path))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }
}

enum SQLiteError: Error, LocalizedError, Equatable {
    case queryFailed(String)

    var errorDescription: String? {
        switch self {
        case .queryFailed(let message):
            return message.isEmpty ? "SQLite query failed." : message
        }
    }
}
