import XCTest
@testable import OpenUsage

/// The menu-bar app and the `hopusage` CLI each hold their own in-memory copy of the shared snapshot
/// cache. A write from one must not erase what the other wrote since it last read.
final class ProviderSnapshotCacheMergeTests: XCTestCase {
    private func makeUserDefaults() -> (UserDefaults, String) {
        let suiteName = "ProviderSnapshotCacheMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        return (defaults, suiteName)
    }

    private func lockURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapshot-cache-lock-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("snapshots.lock")
    }

    private func snapshot(_ id: String, used: Double, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: id, displayName: id,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: date
        )
    }

    func testTwoWritersThatReadEarlyKeepEachOthersProviders() {
        let (defaults, suite) = makeUserDefaults()
        let lock = lockURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", lockURL: lock)
            .store(snapshot("claude", used: 1, at: start), producedByIdentityKey: "claude-old")
        // Both "processes" read the cache before either writes (separate UserDefaults objects on the
        // same suite stand in for the app and the CLI).
        let app = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        let cli = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        _ = app.loadSnapshots(providerIDs: ["claude", "cursor"])
        _ = cli.loadSnapshots(providerIDs: ["claude", "cursor"])

        app.store(snapshot("cursor", used: 20, at: start.addingTimeInterval(60)))
        cli.store(snapshot("claude", used: 30, at: start.addingTimeInterval(61)), producedByIdentityKey: "claude-new")
        XCTAssertEqual(cli.loadSnapshots(providerIDs: ["cursor"])["cursor"]?.refreshedAt, start.addingTimeInterval(60))

        let reader = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        let all = reader.loadSnapshots(providerIDs: ["claude", "cursor"])
        XCTAssertEqual(all["cursor"]?.refreshedAt, start.addingTimeInterval(60), "the app's Cursor write must survive the CLI's Claude write")
        XCTAssertEqual(all["claude"]?.refreshedAt, start.addingTimeInterval(61))
        XCTAssertEqual(reader.producedByIdentityKey(providerID: "claude"), "claude-new")
        XCTAssertNil(reader.producedByIdentityKey(providerID: "cursor"))
    }

    func testALateWriteOfAnOlderReadingDoesNotReplaceANewerOne() {
        let (defaults, suite) = makeUserDefaults()
        let lock = lockURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let slow = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", lockURL: lock)
        let fast = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        _ = slow.loadSnapshots(providerIDs: ["cursor"])

        fast.store(snapshot("cursor", used: 50, at: start.addingTimeInterval(120)), producedByIdentityKey: "new")
        slow.store(snapshot("cursor", used: 10, at: start), producedByIdentityKey: "old")

        let reader = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        XCTAssertEqual(reader.loadSnapshots(providerIDs: ["cursor"])["cursor"]?.refreshedAt, start.addingTimeInterval(120))
        XCTAssertEqual(reader.producedByIdentityKey(providerID: "cursor"), "new")
        // The late writer's own view catches up with the newer reading instead of keeping its old one.
        XCTAssertEqual(slow.loadSnapshots(providerIDs: ["cursor"])["cursor"]?.refreshedAt, start.addingTimeInterval(120))
    }

    func testDeferredWritesMergeOnPersist() {
        let (defaults, suite) = makeUserDefaults()
        let lock = lockURL()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let app = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", lockURL: lock)
        _ = app.loadSnapshots(providerIDs: ["cursor"])
        ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
            .store(snapshot("claude", used: 5, at: start))

        app.store(snapshot("cursor", used: 7, at: start), persist: false)
        app.persistPending()

        let reader = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", lockURL: lock)
        XCTAssertEqual(Set(reader.loadSnapshots(providerIDs: ["claude", "cursor"]).keys), ["claude", "cursor"])
    }
}
