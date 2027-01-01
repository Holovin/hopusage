import Foundation
import os
import XCTest
@testable import OpenUsage

final class JSONLAppendCacheTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var logs: URL { directory.appendingPathComponent("input") }
    private var url: URL { logs.appendingPathComponent("events.jsonl") }
    private var persistence: JSONLScanCachePersistence {
        .init(namespace: "append", schemaVersion: 1, directory: directory.appendingPathComponent("cache"),
              writeDebounce: .seconds(60))
    }
    private var records: URL { JSONLScanCachePaths.recordsDirectory(persistence: persistence, identity: "home") }
    private var scanner: IncrementalJSONLScanner<Int> { IncrementalJSONLScanner(persistence: persistence) }
    private let parsed = OSAllocatedUnfairLock(initialState: 0)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(String(repeating: "1\n", count: 512).utf8).write(to: url)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func append(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func read(_ scanner: IncrementalJSONLScanner<Int>, added: [Int] = [], save: Bool = true) async {
        let parser = JSONLTailParser<Int>.stateless { [parsed] bytes in
            let values = bytes.split(separator: UInt8(ascii: "\n")).compactMap { Int(String(decoding: $0, as: UTF8.self)) }
            parsed.withLock { $0 += values.count }
            return values
        }
        let result = await scanner.items(from: JSONLScanning.jsonlFiles(under: logs), since: .distantPast,
                                         cacheIdentity: "home", tailParser: parser)
        XCTAssertEqual(result, Array(repeating: 1, count: 512) + added)
        if save { await scanner.flushPendingWrites() }
    }

    private func recordURLs() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
    }

    func testMultipleAppendsAcrossRelaunchCompactAndRemoveTheTail() async throws {
        let first = scanner
        await read(first)
        let base = try XCTUnwrap(try recordURLs().first)
        let bytes = try Data(contentsOf: base)
        try append("2\n")
        await read(first, added: [2])
        let second = scanner
        try append("3\n")
        await read(second, added: [2, 3])
        XCTAssertEqual(parsed.withLock { $0 }, 514)
        XCTAssertEqual(try Data(contentsOf: base), bytes)
        XCTAssertEqual(try recordURLs().count, 2)
        try append(String(repeating: "4\n", count: 127))
        let all = [2, 3] + Array(repeating: 4, count: 127)
        await read(second, added: all)
        XCTAssertEqual(try recordURLs().count, 1)
        await read(scanner, added: all)
        XCTAssertEqual(parsed.withLock { $0 }, 641)
    }

    func testCorruptTailReparsesTheSourceAndReplacesBothParts() async throws {
        let first = scanner
        await read(first)
        try append("2\n")
        await read(first, added: [2])
        let tail = try XCTUnwrap(try recordURLs().first { $0.lastPathComponent.hasSuffix(".tail.plist") })
        try Data("damaged".utf8).write(to: tail)
        await read(scanner, added: [2])
        XCTAssertEqual(parsed.withLock { $0 }, 1_026)
        XCTAssertEqual(try recordURLs().count, 1)
        await read(scanner, added: [2])
        XCTAssertEqual(parsed.withLock { $0 }, 1_026)
    }

    func testIfAnotherWriterReplacesTheBaseTheAppRetriesWithAFullRecord() async throws {
        let app = scanner
        await read(app)
        try append("2\n")
        await read(app, added: [2], save: false)
        // The second writer did not resume and published a new full record.
        let cli = scanner
        _ = await cli.items(from: JSONLScanning.jsonlFiles(under: logs), since: .distantPast,
                            cacheIdentity: "home", parse: { bytes in
            bytes.split(separator: UInt8(ascii: "\n")).compactMap { Int(String(decoding: $0, as: UTF8.self)) }
        })
        await cli.flushPendingWrites()
        await app.flushPendingWrites()
        XCTAssertEqual(try recordURLs().count, 1)
        await read(scanner, added: [2])
        XCTAssertEqual(parsed.withLock { $0 }, 513)
    }

    func testAgingOutOneOfTwoLogsRemovesBothOfItsRecords() async throws {
        let app = scanner
        await read(app)
        try append("2\n")
        await read(app, added: [2])
        let other = logs.appendingPathComponent("other.jsonl")
        try Data("9".utf8).write(to: other)
        let future = Date().addingTimeInterval(3600)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: other.path)
        let read = await app.items(from: JSONLScanning.jsonlFiles(under: logs), since: future.addingTimeInterval(-1),
                                   cacheIdentity: "home", parse: ParseCounter().parse)
        XCTAssertEqual(read, [9])
        await app.flushPendingWrites()
        XCTAssertEqual(try recordURLs().count, 1)
    }

    func testOneShotDrainOnlyFlushesScannersUsedInTheRequest() async throws {
        let app = scanner
        await read(app, save: false)
        let cli = scanner
        let pending = PendingJSONLWrites()
        await PendingJSONLWrites.$current.withValue(pending) {
            await read(cli, save: false)
        }
        await pending.flush()
        let appCount = await app.pendingUpsertCountForTesting(identity: "home")
        let cliCount = await cli.pendingUpsertCountForTesting(identity: "home")
        XCTAssertEqual(appCount, 1)
        XCTAssertEqual(cliCount, 0)
        XCTAssertEqual(try recordURLs().count, 1)
        await app.flushPendingWrites()
    }

    func testSavedFileVersionDoesNotDependOnTheVolumeDeviceNumber() throws {
        let version = try XCTUnwrap(JSONLScanning.statRegularFile(path: url.path)?.version)
        var saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(version)) as? [String: Any])
        XCTAssertEqual(Set(saved.keys), ["inode", "changeSeconds", "changeNanoseconds"])
        // macOS can number the same volume differently after a reboot. Records that still carry it match.
        saved["device"] = 1
        let decoded = try JSONDecoder().decode(
            JSONLScanning.FileVersion.self, from: JSONSerialization.data(withJSONObject: saved)
        )
        XCTAssertEqual(decoded, version)
    }

    func testMissingBaseCannotLeaveAnOrphanTail() async throws {
        let app = scanner
        await read(app)
        let base = try XCTUnwrap(try recordURLs().first)
        try append("2\n")
        await read(app, added: [2], save: false)
        try FileManager.default.removeItem(at: base)
        await app.flushPendingWrites()
        await read(scanner, added: [2])
        XCTAssertEqual(parsed.withLock { $0 }, 513)
        XCTAssertEqual(try recordURLs().count, 1)
    }
}
