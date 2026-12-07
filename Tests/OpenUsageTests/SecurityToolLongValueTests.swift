import Foundation
import Security
import XCTest
@testable import OpenUsage

/// Re-review of item 6: `security -i` reads at most 4095 characters per line (checked locally with a
/// harmless `find-generic-password` lookup: 4095 parses as one command, 4096 spills the rest into a
/// second "unknown command" that `security` echoes to stderr). A credential whose command doesn't fit
/// must not be saved truncated, and no part of it may reach the log.
final class SecurityToolLongValueTests: XCTestCase {
    /// Emulates `security -i` for the two commands the accessor sends: lines longer than 4095
    /// characters are cut there and the rest runs as its own command; words split on spaces, with
    /// `"…"` quoting and `\\` / `\"` escapes inside quotes.
    final class FakeSecurityTool: ProcessRunning, @unchecked Sendable {
        var items: [String: Data] = [:]
        var interactiveRuns = 0
        /// `-T` / `-A` options seen on saves: the accessor must not change who may read the item.
        var accessOptionsSeen: [String] = []

        func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
            try run(executable: executable, arguments: arguments, environment: environment, timeout: timeout, standardInput: nil)
        }

        func run(
            executable: String, arguments: [String], environment: [String: String],
            timeout: TimeInterval, standardInput: Data?
        ) throws -> ProcessResult {
            if arguments.first == "find-generic-password" {
                guard let service = value(after: "-s", in: arguments), let data = items[service] else {
                    return ProcessResult(exitCode: Int32(errSecItemNotFound & 0xFF), stdout: "", stderr: "not found")
                }
                return ProcessResult(exitCode: 0, stdout: String(decoding: data, as: UTF8.self) + "\n", stderr: "")
            }
            interactiveRuns += 1
            var stderr = ""
            let input = String(decoding: standardInput ?? Data(), as: UTF8.self)
            for line in input.split(separator: "\n", omittingEmptySubsequences: true) {
                var rest = Substring(line)
                while !rest.isEmpty {
                    let chunk = rest.prefix(4095)
                    rest = rest.dropFirst(chunk.count)
                    stderr += execute(String(chunk))
                }
            }
            return ProcessResult(exitCode: 0, stdout: "", stderr: stderr)
        }

        private func execute(_ line: String) -> String {
            let words = Self.words(line)
            guard words.first == "add-generic-password" else {
                return "security: unknown command \"\(words.first ?? "")\"\n\(words.first ?? ""): returned 1\n"
            }
            accessOptionsSeen += words.filter { $0 == "-T" || $0 == "-A" }
            guard let service = value(after: "-s", in: words), let hex = value(after: "-X", in: words),
                  let data = Data(hexString: hex)
            else { return "add-generic-password: returned -50\n" }
            items[service] = data
            return ""
        }

        private func value(after flag: String, in words: [String]) -> String? {
            guard let index = words.firstIndex(of: flag), words.indices.contains(index + 1) else { return nil }
            return words[index + 1]
        }

        static func words(_ line: String) -> [String] {
            var words: [String] = []
            var current = ""
            var inQuotes = false
            var escaped = false
            var started = false
            for character in line {
                if escaped { current.append(character); escaped = false; continue }
                if inQuotes, character == "\\" { escaped = true; continue }
                if character == "\"" { inQuotes.toggle(); started = true; continue }
                if character == " ", !inQuotes {
                    if started || !current.isEmpty { words.append(current) }
                    current = ""; started = false
                    continue
                }
                current.append(character)
            }
            if started || !current.isEmpty { words.append(current) }
            return words
        }
    }

    private func captureLogs(_ operation: () throws -> Void) rethrows -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecurityToolLongValueTests.\(UUID().uuidString)", isDirectory: true)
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

    /// What callers get: `security -w` ends its output with a newline, which `KeychainAccessor` trims.
    private func readBack(_ accessor: SecurityToolItemAccessor, account: String = "me") -> Data? {
        accessor.readGenericPasswordData(service: "Claude Code-credentials", account: account).data
            .map { Data(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).utf8) }
    }

    private func credential(bytes: Int) -> Data {
        let marker = "SECRET-\(UUID().uuidString)-"
        var text = #"{"claudeAiOauth":{"accessToken":""# + marker
        while text.utf8.count < bytes - 3 { text += "x" }
        text += #""}}"#
        return Data(text.utf8)
    }

    func testShortCredentialRoundTripsExactlyWithoutChangingAccess() {
        let tool = FakeSecurityTool()
        let accessor = SecurityToolItemAccessor(processRunner: tool)
        let value = credential(bytes: 1_500)

        let status = accessor.updateGenericPasswordData(service: "Claude Code-credentials", account: "me", data: value)

        XCTAssertEqual(status, errSecSuccess)
        XCTAssertEqual(readBack(accessor), value)
        XCTAssertEqual(tool.accessOptionsSeen, [], "a save must not add or replace trusted apps")
    }

    func testLongCredentialIsRefusedWholeAndTheStoredOneStaysUsable() throws {
        // With account "you" the cut lands on a whole hex byte, so a cut line would parse and save.
        let tool = FakeSecurityTool()
        let accessor = SecurityToolItemAccessor(processRunner: tool)
        let previous = credential(bytes: 400)
        XCTAssertEqual(accessor.updateGenericPasswordData(service: "Claude Code-credentials", account: "you", data: previous), errSecSuccess)
        let long = credential(bytes: 3_000)
        let secretTail = String(decoding: long.suffix(40), as: UTF8.self)
        let hexTail = long.suffix(40).map { String(format: "%02x", $0) }.joined()
        let runsBefore = tool.interactiveRuns

        var status: OSStatus = errSecSuccess
        let logs = captureLogs {
            status = accessor.updateGenericPasswordData(service: "Claude Code-credentials", account: "you", data: long)
        }

        XCTAssertNotEqual(status, errSecSuccess)
        XCTAssertEqual(readBack(accessor, account: "you"), previous,
                       "a refused save must leave the previous credential exactly as it was")
        XCTAssertEqual(tool.interactiveRuns, runsBefore, "nothing that could save a truncated value may run")
        XCTAssertFalse(logs.contains(secretTail))
        XCTAssertFalse(logs.contains(String(hexTail.prefix(32))))
        XCTAssertTrue(logs.contains("Claude Code-credentials"), "the failure is still logged loudly")
    }

    func testTheLargestValueThatFitsOneLineIsSavedExactly() {
        let tool = FakeSecurityTool()
        let accessor = SecurityToolItemAccessor(processRunner: tool)
        let fits = SecurityToolItemAccessor.maxSavableBytes(service: "Claude Code-credentials", account: "me")
        let value = credential(bytes: fits)

        XCTAssertEqual(accessor.updateGenericPasswordData(service: "Claude Code-credentials", account: "me", data: value), errSecSuccess)
        XCTAssertEqual(readBack(accessor), value)
        XCTAssertNotEqual(accessor.updateGenericPasswordData(service: "Claude Code-credentials", account: "me", data: value + Data("x".utf8)),
                          errSecSuccess)
    }

    /// An `-i` run whose stderr shows a spilled line is a failure, and its stderr (which can quote the
    /// spilled hex) is never logged.
    func testSpilledLineOutputIsTreatedAsFailureAndNotLogged() {
        let hex = String(repeating: "ab", count: 30)
        let runner = SecretArgumentTests.RecordingRunner(ProcessResult(
            exitCode: 0, stdout: "", stderr: "security: unknown command \"\(hex)\"\n\(hex): returned 1\n"
        ))
        var status: OSStatus = errSecSuccess
        let logs = captureLogs {
            status = SecurityToolItemAccessor(processRunner: runner)
                .updateGenericPasswordData(service: "cursor-access-token", account: "u", data: Data("t".utf8))
        }
        XCTAssertNotEqual(status, errSecSuccess)
        XCTAssertFalse(logs.contains(hex))
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
