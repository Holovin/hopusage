import XCTest
@testable import OpenUsage

/// The app and `hopusage` append to the same log file, each with its own `LogFile`. Interleaved
/// writes and a rotation by either one must keep every line whole, in the current file or the archive.
final class LogFileSharedWriterTests: XCTestCase {
    func testTwoWritersInterleaveAndRotateWithoutLosingOrTearingLines() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("logfile-shared-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        // 40 lines of 24 bytes (960) against a 600-byte cap: one rotation, and all of it fits in file + archive.
        let app = LogFile(directory: dir, fileName: "HopUsage.log", maxBytes: 600)
        let cli = LogFile(directory: dir, fileName: "HopUsage.log", maxBytes: 600)
        app.open()
        cli.open()

        var expected: [String] = []
        for index in 0..<20 {
            for (name, sink) in [("app", app), ("cli", cli)] {
                let line = "\(name) line \(String(format: "%03d", index)) xxxxxxxxxx"
                sink.append(line)
                expected.append(line)
            }
        }

        let current = (try? String(contentsOf: dir.appendingPathComponent("HopUsage.log"), encoding: .utf8)) ?? ""
        let archive = (try? String(contentsOf: dir.appendingPathComponent("HopUsage.1.log"), encoding: .utf8)) ?? ""
        let written = (archive + current).split(separator: "\n").map(String.init)
        XCTAssertFalse(archive.isEmpty, "precondition: the cap forced a rotation")
        XCTAssertEqual(Set(written), Set(expected), "every line, whole")
        XCTAssertEqual(written.count, expected.count, "no duplicates or fragments")
    }
}
