import XCTest
@testable import OpenUsage

@MainActor
final class BilledUsageRowCacheTests: XCTestCase {
    private let cache = BilledUsageRowCache(logTag: "test", refreshInterval: { 7_200 }, now: { .distantPast })
    private let fresh = MetricLine.badge(label: "Usage", text: "Fresh")
    private let stale = MetricLine.badge(label: "Usage", text: "Stale")

    private func read(_ fetch: () async throws -> MetricLine) async -> BilledUsageRowCache.Result {
        await cache.current(loadKey: { "test" }, periodStart: { .distantPast }, rateLimit: { _ in nil }) { _, _ in
            try await fetch()
        }
    }

    func testCancellationDoesNotStartANewBillingInterval() async {
        let cancelled = await read { throw CancellationError() }
        XCTAssertNil(cancelled.warning)
        let retry = await read { self.fresh }
        XCTAssertEqual(retry.line, fresh)
    }

    func testInvalidatingDuringTheKeyReadSkipsTheRequest() async {
        let result = await cache.current(
            loadKey: { self.cache.invalidate(); return "old" },
            periodStart: { .distantPast }, rateLimit: { _ in nil }
        ) { _, _ in
            XCTFail("Should not use a superseded key")
            return self.stale
        }
        XCTAssertNil(result.line)
    }

    func testInvalidatedResultCannotOverwriteANewerRequest() async {
        let old = await read {
            self.cache.invalidate()
            _ = await self.read { self.fresh }
            return self.stale
        }
        XCTAssertNil(old.line)
        let cached = await read { XCTFail("Expected the newer cached reading"); return self.stale }
        XCTAssertEqual(cached.line, fresh)
    }

    func testCancelledCallerReturningNormallyCannotFillTheCache() async {
        let task = Task {
            await self.read {
                withUnsafeCurrentTask { $0?.cancel() }
                return self.stale
            }
        }
        let cancelled = await task.value
        XCTAssertNil(cancelled.line)
        let retry = await read { self.fresh }
        XCTAssertEqual(retry.line, fresh)
    }
}
