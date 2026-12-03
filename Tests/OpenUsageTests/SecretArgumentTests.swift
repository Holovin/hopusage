import Security
import XCTest
@testable import OpenUsage

/// Secrets written through `security` and `sqlite3` must never appear in the child's argv (readable by
/// any local process via `ps`), in the log, or in an error shown to the user.
final class SecretArgumentTests: XCTestCase {
    private let secret = "s3cr3t-token-\(UUID().uuidString)"

    final class RecordingRunner: ProcessRunning, @unchecked Sendable {
        var result: ProcessResult
        var calls: [(executable: String, arguments: [String], standardInput: Data?)] = []

        init(_ result: ProcessResult) { self.result = result }

        func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
            try run(executable: executable, arguments: arguments, environment: environment, timeout: timeout, standardInput: nil)
        }

        func run(
            executable: String, arguments: [String], environment: [String: String],
            timeout: TimeInterval, standardInput: Data?
        ) throws -> ProcessResult {
            calls.append((executable, arguments, standardInput))
            return result
        }
    }

    private func captureLogs(_ operation: () throws -> Void) rethrows -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecretArgumentTests.\(UUID().uuidString)", isDirectory: true)
        let sink = LogFile(directory: directory, fileName: "HopUsage.log")
        sink.open()
        let originalSink = AppLog.sink
        AppLog.sink = sink
        AppLog.reloadLevel(.debug)
        defer {
            AppLog.sink = originalSink
            AppLog.reloadLevel()
            try? FileManager.default.removeItem(at: directory)
        }
        try operation()
        return (try? String(contentsOf: directory.appendingPathComponent("HopUsage.log"), encoding: .utf8)) ?? ""
    }

    func testKeychainWriteKeepsTheSecretOutOfArgvAndLogs() {
        let runner = RecordingRunner(ProcessResult(exitCode: 0, stdout: "", stderr: "add-generic-password: returned -25308\n"))
        var status: OSStatus = 0
        let logs = captureLogs {
            status = SecurityToolItemAccessor(processRunner: runner)
                .updateGenericPasswordData(service: "cursor-access-token", account: "cursor-user", data: Data(secret.utf8))
        }

        XCTAssertEqual(status, errSecInteractionNotAllowed)
        let call = runner.calls.first
        XCTAssertEqual(call?.executable, "/usr/bin/security")
        XCTAssertFalse(call?.arguments.contains { $0.contains(secret) } ?? true, "secret leaked into argv")
        XCTAssertFalse(logs.contains(secret), "secret leaked into the log")
        let stdin = String(decoding: call?.standardInput ?? Data(), as: UTF8.self)
        XCTAssertFalse(stdin.contains(secret), "stdin carries hex, never the raw secret")
        XCTAssertTrue(stdin.contains(Data(secret.utf8).map { String(format: "%02x", $0) }.joined()))
        XCTAssertTrue(stdin.hasPrefix(#"add-generic-password -U -a "cursor-user" -s "cursor-access-token" -X "#))
    }

    func testKeychainWriteQuotesAccountAndServiceForSecurity() {
        let runner = RecordingRunner(ProcessResult(exitCode: 0, stdout: "", stderr: ""))
        let status = SecurityToolItemAccessor(processRunner: runner)
            .updateGenericPasswordData(service: #"Claude "Code"\x"#, account: nil, data: Data("v".utf8))

        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(runner.calls.first?.arguments, ["-i"])
        XCTAssertEqual(
            String(decoding: runner.calls.first?.standardInput ?? Data(), as: UTF8.self),
            #"add-generic-password -U -a "" -s "Claude \"Code\"\\x" -X 76"# + "\n"
        )
    }

    func testCursorStateDBWriteKeepsTheTokenOutOfArgvErrorsAndLogs() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecretArgumentTests.db.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.vscdb").path
        // sqlite3 quotes the failing statement back in its error output.
        let runner = RecordingRunner(ProcessResult(
            exitCode: 1, stdout: "",
            stderr: "Parse error near line 1: database is locked\n  INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('cursorAuth/accessToken', '\(secret)');\n"
        ))
        let sqlite = SQLiteCLIAccessor(processRunner: runner)
        var thrown: Error?
        let logs = captureLogs {
            do {
                try sqlite.execute(path: path, sql: "INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('cursorAuth/accessToken', '\(secret)');")
            } catch {
                thrown = error
                AppLog.error(.auth, "write failed: \(error.localizedDescription)")
            }
        }

        XCTAssertNotNil(thrown)
        XCTAssertFalse(runner.calls.first?.arguments.contains { $0.contains(secret) } ?? true, "secret leaked into argv")
        XCTAssertFalse(thrown?.localizedDescription.contains(secret) ?? true, "secret leaked into the error")
        XCTAssertFalse(logs.contains(secret), "secret leaked into the log")
        XCTAssertTrue(String(decoding: runner.calls.first?.standardInput ?? Data(), as: UTF8.self).contains("INSERT OR REPLACE"))
    }
}
