import Darwin
import Foundation
import XCTest
@testable import OpenUsage

/// Scans while a persisted cache is still being read. An exclusive lock on the cache's lock file keeps
/// the load waiting for as long as a test needs.
final class JSONLScanCacheLoadingTests: XCTestCase {
    private var base: URL!
    private var file: JSONLScanning.DiscoveredFile!
    private var persistence: JSONLScanCachePersistence!

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenUsageCacheLoading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("usage.jsonl")
        try Data("7".utf8).write(to: url)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        file = JSONLScanning.DiscoveredFile(
            path: url.path,
            size: try XCTUnwrap(values.fileSize),
            mtime: try XCTUnwrap(values.contentModificationDate)
        )
        persistence = JSONLScanCachePersistence(
            namespace: "test",
            schemaVersion: 1,
            directory: base.appendingPathComponent("cache"),
            writeDebounce: .milliseconds(1)
        )
        let seed = IncrementalJSONLScanner<Int>(persistence: persistence)
        _ = await seed.items(
            from: [file], since: .distantPast, cacheIdentity: "home-a", parse: ParseCounter().parse
        )
        await seed.waitForPendingWritesForTesting()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    func testAnotherHomeScansWhileOneCacheIsStillLoading() async throws {
        let scanner = IncrementalJSONLScanner<Int>(persistence: persistence)
        let lock = try HeldCacheLock(persistence: persistence, identity: "home-a")
        defer { lock.release() }
        let file = file!
        let counter = ParseCounter()
        let loading = scan(scanner, counter: counter)
        let queued = scan(scanner, counter: counter)

        let otherHomeFinished = expectation(description: "home-b finished while home-a was loading")
        let otherHome = Task {
            await waitUntilLoading(scanner)
            let items = await scanner.items(
                from: [file], since: .distantPast, cacheIdentity: "home-b", parse: ParseCounter().parse
            )
            otherHomeFinished.fulfill()
            return items
        }
        await fulfillment(of: [otherHomeFinished], timeout: 10)
        lock.release()

        let otherHomeItems = await otherHome.value
        let loadedItems = await loading.value
        let queuedItems = await queued.value
        XCTAssertEqual(otherHomeItems, [7])
        XCTAssertEqual(loadedItems, [7])
        XCTAssertEqual(queuedItems, [7])
        XCTAssertEqual(counter.count, 0)
        await scanner.waitForPendingWritesForTesting()
    }

    func testCancellingTheLoadingScanKeepsTheLoadedCacheForTheNextOne() async throws {
        let scanner = IncrementalJSONLScanner<Int>(persistence: persistence)
        let lock = try HeldCacheLock(persistence: persistence, identity: "home-a")
        defer { lock.release() }
        let counter = ParseCounter()
        // Either one may get to load; the other queues behind it. Both are cancelled.
        let scans = [scan(scanner, counter: counter), scan(scanner, counter: counter)]

        let cancelledWhileLoading = expectation(description: "the scan was cancelled while its cache loaded")
        let cancellation = Task {
            await waitUntilLoading(scanner)
            scans.forEach { $0.cancel() }
            cancelledWhileLoading.fulfill()
        }
        await fulfillment(of: [cancelledWhileLoading], timeout: 10)
        lock.release()
        await cancellation.value

        for cancelled in scans {
            let items = await cancelled.value
            XCTAssertNil(items)
        }
        let nextItems = await scan(scanner, counter: counter).value
        XCTAssertEqual(nextItems, [7])
        XCTAssertEqual(counter.count, 0, "the cache loaded for the cancelled scan must not be parsed again")
    }

    private func scan(_ scanner: IncrementalJSONLScanner<Int>, counter: ParseCounter) -> Task<[Int]?, Never> {
        Task { [file] in
            await scanner.items(
                from: [file!], since: .distantPast, cacheIdentity: "home-a", parse: counter.parse
            )
        }
    }
}

/// One home-a scan queues only once the other holds the home, and that one gives up the actor for the
/// first time at its load.
private func waitUntilLoading(_ scanner: IncrementalJSONLScanner<Int>) async {
    while await scanner.queuedScanCountForTesting(identity: "home-a") == 0 {
        try? await Task.sleep(for: .milliseconds(1))
    }
}

private final class HeldCacheLock: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?

    init(persistence: JSONLScanCachePersistence, identity: String) throws {
        let path = JSONLScanCachePaths.lockURL(persistence: persistence, identity: identity).path
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        descriptor = fd
    }

    func release() {
        lock.withLock {
            guard let fd = descriptor else { return }
            flock(fd, LOCK_UN)
            Darwin.close(fd)
            descriptor = nil
        }
    }
}
