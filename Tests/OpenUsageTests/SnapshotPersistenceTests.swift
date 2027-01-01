import Darwin
import Foundation
import os
import XCTest
@testable import OpenUsage

@MainActor
final class SnapshotPersistenceTests: XCTestCase {
    /// Block only a merge read after the initial mirror was loaded. The safety timeout fails the
    /// test if the writer needs the main actor, instead of hanging the entire suite.
    private final class ProbedDefaults: UserDefaults {
        let started = XCTestExpectation(description: "The writer reached the merge read")
        let release = DispatchSemaphore(value: 0)
        let blockNextRead = OSAllocatedUnfairLock(initialState: false)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let writesOnMainThread = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let failSyncNumber = OSAllocatedUnfairLock(initialState: 0)

        override func synchronize() -> Bool {
            let fail = failSyncNumber.withLock { remaining in
                guard remaining > 0 else { return false }
                remaining -= 1
                return remaining == 0
            }
            return !fail && super.synchronize()
        }

        override func data(forKey key: String) -> Data? {
            let block = blockNextRead.withLock { armed in
                defer { armed = false }
                return armed
            }
            if block {
                started.fulfill()
                if release.wait(timeout: .now() + 5) != .success {
                    timedOut.withLock { $0 = true }
                }
            }
            return super.data(forKey: key)
        }

        override func set(_ value: Any?, forKey key: String) {
            if key == "snapshots" { writesOnMainThread.withLock { $0.append(Thread.isMainThread) } }
            super.set(value, forKey: key)
        }
    }

    private func setupCache() -> (ProbedDefaults, ProviderSnapshotCache) {
        let suite = "SnapshotPersistenceTests.\(UUID().uuidString)"
        let defaults = ProbedDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return (defaults, ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots"))
    }

    private func reading(_ seconds: TimeInterval) -> ProviderSnapshot {
        ProviderSnapshot(providerID: "codex", displayName: "Codex", lines: [],
                         refreshedAt: Date(timeIntervalSince1970: seconds))
    }

    func testFailedSynchronizationKeepsOnlyTheLatestWriteForRetry() async {
        for failure in [1, 2] {
            let (defaults, cache) = setupCache()
            defaults.failSyncNumber.withLock { $0 = failure }
            cache.store(reading(10), producedByIdentityKey: "old", persist: false)
            _ = await cache.persistPendingInBackground()
            XCTAssertTrue(cache.hasPendingWrite(for: "codex"))
            if failure == 1 { XCTAssertNil(defaults.data(forKey: "snapshots")) }
            if failure == 2 { cache.store(reading(20), producedByIdentityKey: "new", persist: false) }
            _ = await cache.persistPendingInBackground()
            XCTAssertFalse(cache.hasPendingWrite(for: "codex"))
            let relaunch = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
            XCTAssertEqual(relaunch.producedByIdentityKey(providerID: "codex"), failure == 1 ? "old" : "new")
        }
    }

    func testUnavailableFileLockDoesNotAllowAnUnlockedWrite() async throws {
        let (defaults, _) = setupCache()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = directory.appendingPathComponent("snapshots.lock")
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", lockURL: lock)
        cache.store(reading(10), persist: false)
        _ = await cache.persistPendingInBackground()
        XCTAssertTrue(cache.hasPendingWrite(for: "codex"))
        XCTAssertNil(defaults.data(forKey: "snapshots"))
        try FileManager.default.removeItem(at: lock)
        _ = await cache.persistPendingInBackground()
        XCTAssertFalse(cache.hasPendingWrite(for: "codex"))
        XCTAssertNotNil(defaults.data(forKey: "snapshots"))
    }

    func testBusyFileLockBoundsExitAndCanBeRetried() throws {
        let (defaults, _) = setupCache()
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fd = Darwin.open(lock.path, O_CREAT | O_EXCL | O_RDWR, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { return XCTFail("Could not create test lock") }
        defer { Darwin.close(fd); try? FileManager.default.removeItem(at: lock) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", lockURL: lock)
        cache.store(reading(10), persist: false)
        let started = ContinuousClock.now
        cache.persistPending()
        XCTAssertLessThan(started.duration(to: .now), .seconds(2))
        XCTAssertTrue(cache.hasPendingWrite(for: "codex"))
        XCTAssertNil(defaults.data(forKey: "snapshots"))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        cache.persistPending()
        XCTAssertFalse(cache.hasPendingWrite(for: "codex"))
        XCTAssertNotNil(defaults.data(forKey: "snapshots"))
    }

    func testAnEncodingFailureIsNotAcknowledgedAsASuccess() async {
        let (defaults, cache) = setupCache()
        var invalid = reading(10)
        invalid.lines = [.progress(label: "Weekly", used: .nan, limit: 100, format: .percent)]
        cache.store(invalid, persist: false)
        _ = await cache.persistPendingInBackground()
        XCTAssertTrue(cache.hasPendingWrite(for: "codex"))
        XCTAssertNil(defaults.data(forKey: "snapshots"))
        cache.store(reading(11))
        XCTAssertFalse(cache.hasPendingWrite(for: "codex"))
        XCTAssertNotNil(defaults.data(forKey: "snapshots"))
    }

    func testThirtyCardsProduceOneBackgroundWrite() async throws {
        let (defaults, cache) = setupCache()
        let ids = (0..<30).map { "account\($0)" }
        let started = ContinuousClock.now
        for id in ids {
            let snapshot = ProviderSnapshot(
                providerID: id, displayName: "Card",
                lines: (0..<6).map { .progress(label: "m\($0)", used: 10, limit: 100, format: .percent) },
                refreshedAt: Date()
            )
            cache.store(snapshot, persist: false)
        }
        let queued = ContinuousClock.now
        XCTAssertEqual(defaults.writesOnMainThread.withLock { $0 }, [])
        _ = await cache.persistPendingInBackground()
        let drained = ContinuousClock.now
        let data = try XCTUnwrap(defaults.data(forKey: "snapshots"))
        print("Snapshots \(data.count) bytes, staging \(started.duration(to: queued)), writer \(queued.duration(to: drained))")
        XCTAssertEqual(defaults.writesOnMainThread.withLock { $0 }, [false])
        let fresh = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        XCTAssertEqual(fresh.loadSnapshots(providerIDs: ids).count, ids.count)
    }

    func testLateMergeDoesNotRollBackAMoreRecentInMemoryUpdate() async {
        let (defaults, cache) = setupCache()
        cache.store(reading(20), producedByIdentityKey: "stored")
        cache.store(reading(10), producedByIdentityKey: "late", persist: false)
        defaults.blockNextRead.withLock { $0 = true }
        let first = Task { await cache.persistPendingInBackground() }
        await fulfillment(of: [defaults.started], timeout: 5)
        cache.store(reading(30), producedByIdentityKey: "latest", persist: false)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), "latest")
        defaults.release.signal()
        let discarded = await first.value
        XCTAssertTrue(discarded.isEmpty)
        XCTAssertFalse(defaults.timedOut.withLock { $0 })
        XCTAssertEqual(cache.loadSnapshots(providerIDs: ["codex"])["codex"], reading(30))
        _ = await cache.persistPendingInBackground()
        XCTAssertEqual(defaults.writesOnMainThread.withLock { $0 }, [false, false])
        let fresh = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        XCTAssertEqual(fresh.producedByIdentityKey(providerID: "codex"), "latest")
    }

    func testAnOlderBatchAdoptsTheStoredEntryWithoutReencodingIt() async {
        let (defaults, cache) = setupCache()
        cache.store(reading(20), producedByIdentityKey: "new")
        cache.store(reading(10), producedByIdentityKey: "old", persist: false, settingsGeneration: 3)
        let replacements = await cache.persistPendingInBackground()
        XCTAssertEqual(replacements.first?.owner, "old")
        XCTAssertEqual(replacements.first?.settingsGeneration, 3)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), "new")
        XCTAssertEqual(defaults.writesOnMainThread.withLock { $0.count }, 1)
    }
}
