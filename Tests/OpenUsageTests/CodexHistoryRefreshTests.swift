import XCTest
@testable import OpenUsage

@MainActor
final class CodexHistoryRefreshTests: XCTestCase {
    func testSlowScanDoesNotBlockOrRestartAndCompletedResultIsCollected() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var continuation: CheckedContinuation<Int, Never>?
        var starts = 0
        let operation: @MainActor () async -> Int = {
            starts += 1
            return await withCheckedContinuation { continuation = $0 }
        }
        let first = await refresh.value(wait: .zero, key: 0, operation: operation)
        XCTAssertNil(first)
        while continuation == nil { await Task.yield() }
        let second = await refresh.value(wait: .zero, key: 0, operation: operation)
        XCTAssertNil(second)
        XCTAssertEqual(starts, 1)
        continuation?.resume(returning: 42)
        let completed = await refresh.value(wait: .seconds(1), key: 0, operation: operation)
        XCTAssertEqual(completed, 42)
        XCTAssertEqual(starts, 1)
        let next = await refresh.value(wait: .seconds(1), key: 0) { 43 }
        XCTAssertEqual(next, 43)
    }

    func testCancelledWaitDoesNotDiscardInFlightScan() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var release: CheckedContinuation<Int, Never>?
        let waiter = Task { await refresh.value(wait: .seconds(30), key: 0) {
            await withCheckedContinuation { release = $0 }
        } }
        while release == nil { await Task.yield() }
        waiter.cancel()
        let cancelled = await waiter.value
        XCTAssertNil(cancelled)
        release?.resume(returning: 9)
        let recovered = await refresh.value(wait: .seconds(1), key: 0) { XCTFail("Duplicate scan"); return 0 }
        XCTAssertEqual(recovered, 9)
    }

    func testPositiveBudgetReturnsWithoutWaitingForNonCooperativeScan() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var release: CheckedContinuation<Int, Never>?
        let clock = ContinuousClock()
        let start = clock.now
        let value = await refresh.value(wait: .milliseconds(20), key: 0) {
            await withCheckedContinuation { release = $0 }
        }
        XCTAssertNil(value)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
        release?.resume(returning: 4)
        let completed = await refresh.value(wait: .seconds(1), key: 0) { XCTFail("Duplicate scan"); return 0 }
        XCTAssertEqual(completed, 4)
    }

    func testReleasingOwnerCancelsBackgroundWork() async {
        var refresh: CodexHistoryRefresh<Int, Int>? = CodexHistoryRefresh()
        weak var weakRefresh = refresh
        let started = expectation(description: "started")
        let cancelled = expectation(description: "cancelled")
        _ = await refresh?.value(wait: .zero, key: 0) {
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled.fulfill() }
            return 1
        }
        await fulfillment(of: [started], timeout: 1)
        refresh = nil
        XCTAssertNil(weakRefresh)
        await fulfillment(of: [cancelled], timeout: 1)
    }

    func testFinishedScanWakesTheWaiterBeforeItsBudgetRunsOut() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var release: CheckedContinuation<Int, Never>?
        let clock = ContinuousClock()
        let start = clock.now
        let waiter = Task { await refresh.value(wait: .seconds(30), key: 0) {
            await withCheckedContinuation { release = $0 }
        } }
        while release == nil { await Task.yield() }
        release?.resume(returning: 5)
        let value = await waiter.value
        XCTAssertEqual(value, 5)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(10))
    }

    func testWaiterStartedAfterACancelledOneGetsTheSameScan() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var release: CheckedContinuation<Int, Never>?
        var starts = 0
        let operation: @MainActor () async -> Int = {
            starts += 1
            return await withCheckedContinuation { release = $0 }
        }
        let clock = ContinuousClock()
        let start = clock.now
        let cancelled = Task { await refresh.value(wait: .seconds(30), key: 0, operation: operation) }
        while release == nil { await Task.yield() }
        cancelled.cancel()
        var secondIsWaiting = false
        let second = Task {
            secondIsWaiting = true
            return await refresh.value(wait: .seconds(30), key: 0, operation: operation)
        }
        while !secondIsWaiting { await Task.yield() }
        release?.resume(returning: 6)

        let cancelledValue = await cancelled.value
        let secondValue = await second.value
        XCTAssertNil(cancelledValue)
        XCTAssertEqual(secondValue, 6)
        XCTAssertEqual(starts, 1)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(10))
    }

    func testFinishedScanWakesEveryOverlappingWaiter() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        var release: CheckedContinuation<Int, Never>?
        let clock = ContinuousClock()
        let start = clock.now
        var waiting = 0
        let waiters = (0..<2).map { _ in
            Task {
                waiting += 1
                return await refresh.value(wait: .seconds(10), key: 0) {
                    await withCheckedContinuation { release = $0 }
                }
            }
        }
        while waiting < 2 || release == nil { await Task.yield() }
        release?.resume(returning: 8)

        var values: [Int?] = []
        for waiter in waiters { values.append(await waiter.value) }
        XCTAssertEqual(values.compactMap { $0 }, [8], "one waiter takes the result")
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(5))
    }

    /// The earlier waiter asked for another Fallback Model, so it must not take the new scan's result.
    func testWaiterForAnotherKeyNeverTakesTheResult() async {
        let refresh = CodexHistoryRefresh<Int, String>()
        var releaseOld: CheckedContinuation<Int, Never>?
        var releaseNew: CheckedContinuation<Int, Never>?
        let clock = ContinuousClock()
        let start = clock.now
        let old = Task { await refresh.value(wait: .seconds(10), key: "old") {
            await withCheckedContinuation { releaseOld = $0 }
        } }
        while releaseOld == nil { await Task.yield() }
        // No wait, so the old waiter is the only one there to take the new scan's result.
        let early = await refresh.value(wait: .zero, key: "new") {
            await withCheckedContinuation { releaseNew = $0 }
        }
        XCTAssertNil(early)
        while releaseNew == nil { await Task.yield() }
        releaseNew?.resume(returning: 2)

        let oldValue = await old.value
        XCTAssertNil(oldValue)
        let newValue = await refresh.value(wait: .seconds(1), key: "new") {
            XCTFail("the finished scan must be kept, not repeated")
            return 0
        }
        XCTAssertEqual(newValue, 2)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(5))
        releaseOld?.resume(returning: 1)
    }

    func testFastScanIsIncludedInSameRefresh() async {
        let refresh = CodexHistoryRefresh<Int, Int>()
        let value = await refresh.value(wait: .seconds(1), key: 0) { 7 }
        XCTAssertEqual(value, 7)
    }

    /// A scan finished for another key (an earlier Fallback Model) is dropped, not returned.
    func testScanForAnotherKeyIsDroppedAndRestarted() async {
        let refresh = CodexHistoryRefresh<Int, String?>()
        _ = await refresh.value(wait: .zero, key: "sol") { 1 }
        try? await Task.sleep(for: .milliseconds(100))
        let afterReset = await refresh.value(wait: .seconds(1), key: nil) { 2 }
        XCTAssertEqual(afterReset, 2)
    }
}
