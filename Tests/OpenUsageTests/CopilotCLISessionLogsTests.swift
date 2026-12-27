import XCTest
@testable import OpenUsage

/// `sessionLogs` looks only at `<session>/events.jsonl`. Its list must stay the one the full folder walk
/// gave: the paths key the persistent parse cache, and size and time decide whether a log is read again.
final class CopilotCLISessionLogsTests: XCTestCase {
    private let manager = FileManager.default
    private var base: URL!
    private var state: URL!

    override func setUpWithError() throws {
        base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        state = base.appendingPathComponent("session-state", isDirectory: true)
        try manager.createDirectory(at: state, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try setMode(0o700, "")
        for name in try manager.contentsOfDirectory(atPath: state.path) {
            _ = lchmod(state.appendingPathComponent(name).path, 0o700)
        }
        try manager.removeItem(at: base)
    }

    /// The full walk, filtered to the depth-two `events.jsonl` files.
    private func fullWalk(_ directory: URL) -> [JSONLScanning.DiscoveredFile] {
        let identity = directory.resolvingSymlinksInPath().standardizedFileURL.path
        return JSONLScanning.jsonlFiles(under: directory).filter { file in
            let url = URL(fileURLWithPath: file.path)
            return url.lastPathComponent == "events.jsonl"
                && url.deletingLastPathComponent().deletingLastPathComponent()
                    .resolvingSymlinksInPath().standardizedFileURL.path == identity
        }
    }

    /// Checks the list against the full walk, byte for byte, and returns its session folder names.
    private func sessions(under directory: URL? = nil, line: UInt = #line) -> [String] {
        let directory = directory ?? state!
        let files = CopilotCLIEventLogScanner.sessionLogs(under: directory)
        let expected = fullWalk(directory)
        XCTAssertEqual(files.map { Array($0.path.utf8) }, expected.map { Array($0.path.utf8) }, line: line)
        XCTAssertEqual(files.map(\.size), expected.map(\.size), line: line)
        XCTAssertEqual(files.map(\.mtime), expected.map(\.mtime), line: line)
        return files.map { ($0.path as NSString).deletingLastPathComponent }.map { ($0 as NSString).lastPathComponent }
    }

    private func write(_ path: String, _ text: String = "x") throws {
        let url = state.appendingPathComponent(path)
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func setMode(_ mode: mode_t, _ path: String) throws {
        let target = path.isEmpty ? state.path : state.appendingPathComponent(path).path
        XCTAssertEqual(chmod(target, mode), 0)
    }

    func testFindsEachSessionsOwnLogInPathOrder() throws {
        // "a-b" sorts before "a" by full path, since "-" comes before "/".
        try write("a/events.jsonl", "12345")
        try write("a-b/events.jsonl", "")
        try write(".hidden/events.jsonl")
        try write("Session.app/events.jsonl")
        try write("s p%20#?;:/events.jsonl")
        try write("cafe\u{301}/events.jsonl")
        try write("events.jsonl/events.jsonl")
        try manager.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.123456)],
            ofItemAtPath: state.appendingPathComponent("a/events.jsonl").path
        )
        // Not a session's own log.
        try write("loose.jsonl")
        try write("no-log/workspace.yaml")
        try write("nested/files/events.jsonl")
        try write("other-name/usage.jsonl")

        XCTAssertEqual(
            sessions(), [".hidden", "Session.app", "a-b", "a", "cafe\u{301}", "events.jsonl", "s p%20#?;:"]
        )
    }

    func testAnEventsFileDirectlyInTheFolderIsNotASession() throws {
        try write("events.jsonl")
        try write("a/events.jsonl")
        XCTAssertEqual(sessions(), ["a"])
    }

    func testFileNameCaseIsExact() throws {
        try write("a/events.jsonl")
        try write("b/Events.jsonl")
        try write("c/events.JSONL")
        XCTAssertEqual(sessions(), ["a"])
    }

    func testSymlinks() throws {
        try write("a/events.jsonl")
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outside.appendingPathComponent("events.jsonl"))
        // Neither a symlinked session nor a symlinked log is followed.
        try manager.createSymbolicLink(at: state.appendingPathComponent("linked"), withDestinationURL: outside)
        try write("linked-log/workspace.yaml")
        try manager.createSymbolicLink(
            at: state.appendingPathComponent("linked-log/events.jsonl"),
            withDestinationURL: outside.appendingPathComponent("events.jsonl")
        )
        XCTAssertEqual(sessions(), ["a"])

        // A symlinked `session-state` is, and gives the paths of the real folder.
        let link = base.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: state)
        XCTAssertEqual(sessions(under: link), ["a"])
        XCTAssertEqual(
            CopilotCLIEventLogScanner.sessionLogs(under: link).map(\.path),
            CopilotCLIEventLogScanner.sessionLogs(under: state).map(\.path)
        )
    }

    func testOnlyRegularFilesCount() throws {
        try write("a/events.jsonl")
        try write("folder/events.jsonl/notes.txt")
        try write("pipe/workspace.yaml")
        XCTAssertEqual(mkfifo(state.appendingPathComponent("pipe/events.jsonl").path, 0o600), 0)
        XCTAssertEqual(sessions(), ["a"])
    }

    func testAHardLinkedLogKeepsItsName() throws {
        try write("a/copy.jsonl")
        try manager.linkItem(
            at: state.appendingPathComponent("a/copy.jsonl"), to: state.appendingPathComponent("a/events.jsonl")
        )
        XCTAssertEqual(sessions(), ["a"])
    }

    func testUnreadableAndMissingFolders() throws {
        try write("a/events.jsonl")
        try write("no-list/events.jsonl")
        try setMode(0o300, "no-list")
        try write("no-search/events.jsonl")
        try setMode(0o600, "no-search")
        // An unreadable log is still listed; the reader reports it.
        try write("no-read/events.jsonl")
        try setMode(0, "no-read/events.jsonl")
        XCTAssertEqual(sessions(), ["a", "no-read"])

        for mode: mode_t in [0o300, 0o600, 0] {
            try setMode(mode, "")
            XCTAssertEqual(sessions(), [], String(mode, radix: 8))
        }
        try setMode(0o700, "")
        XCTAssertEqual(sessions(under: base.appendingPathComponent("absent")), [])
        XCTAssertEqual(sessions(under: state.appendingPathComponent("a/events.jsonl")), [])
    }
}
