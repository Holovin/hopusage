import XCTest
@testable import OpenUsage

/// Re-review of item 5: the app and the CLI write the shared snapshot cache within the same second.
/// A late write of an older reading must lose to the newer one — on disk, with its account stamp, in
/// the dashboard, and after a batched pass — and a v9 cache written with whole seconds still reads.
@MainActor
final class SnapshotCacheSubsecondOrderTests: XCTestCase {
    private let second = Date(timeIntervalSince1970: 1_800_000_000)

    private func suite() -> String {
        let name = "SnapshotCacheSubsecondOrderTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return name
    }

    private func lockURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("subsecond-lock-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("snapshots.lock")
    }

    private func cache(_ suite: String, _ lock: URL) -> ProviderSnapshotCache {
        ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "snapshots", ttl: 600, lockURL: lock)
    }

    private func codex(used: Double, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: "codex", displayName: "Codex",
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            refreshedAt: date
        )
    }

    private final class OneShot: ProviderRuntime {
        let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let widgetDescriptors: [WidgetDescriptor] = []
        var snapshot: ProviderSnapshot
        init(_ snapshot: ProviderSnapshot) { self.snapshot = snapshot }
        func refresh() async -> ProviderSnapshot { snapshot }
        func hasLocalCredentials() async -> Bool { true }
    }

    func testALateOlderWriteInTheSameSecondKeepsTheNewerDataAndOwnerOnDisk() {
        let (name, lock) = (suite(), lockURL())
        let cli = cache(name, lock)
        let app = cache(name, lock)
        _ = app.loadSnapshots(providerIDs: ["codex"])

        cli.store(codex(used: 90, at: second.addingTimeInterval(0.9)), producedByIdentityKey: "acct-new")
        app.store(codex(used: 10, at: second.addingTimeInterval(0.1)), producedByIdentityKey: "acct-old")

        let reader = cache(name, lock)
        XCTAssertEqual(reader.loadSnapshots(providerIDs: ["codex"])["codex"]?.lines.first.flatMap(used), 90)
        XCTAssertEqual(reader.producedByIdentityKey(providerID: "codex"), "acct-new")
    }

    func testTheDashboardShowsTheNewerEntryTheCacheKept() async {
        let (name, lock) = (suite(), lockURL())
        let late = OneShot(codex(used: 10, at: second.addingTimeInterval(0.1)))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [late.provider], descriptors: []), providers: [late],
            cache: cache(name, lock), defaults: UserDefaults(suiteName: name)!
        )
        cache(name, lock).store(codex(used: 90, at: second.addingTimeInterval(0.9)))

        _ = await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(store.localSnapshots["codex"]?.lines.first.flatMap(used), 90)
        XCTAssertEqual(store.snapshots["codex"]?.lines.first.flatMap(used), 90)
    }

    func testABatchedPassAlsoAdoptsTheNewerEntryWhenItPersists() async {
        let (name, lock) = (suite(), lockURL())
        let late = OneShot(codex(used: 10, at: second.addingTimeInterval(0.1)))
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [late.provider], descriptors: []), providers: [late],
            cache: cache(name, lock), defaults: UserDefaults(suiteName: name)!
        )
        cache(name, lock).store(codex(used: 90, at: second.addingTimeInterval(0.9)), producedByIdentityKey: nil)

        await store.refreshAll(force: true)

        XCTAssertEqual(cache(name, lock).loadSnapshots(providerIDs: ["codex"])["codex"]?.lines.first.flatMap(used), 90)
        XCTAssertEqual(store.localSnapshots["codex"]?.lines.first.flatMap(used), 90)
        XCTAssertEqual(store.snapshots["codex"]?.lines.first.flatMap(used), 90)
    }

    /// A v9 payload written before fractional seconds still decodes.
    func testWholeSecondV9PayloadStillReads() throws {
        let name = suite()
        let json = """
        {"snapshots":{"codex":{"providerID":"codex","displayName":"Codex","lines":[],"refreshedAt":"2027-01-15T08:00:00Z"}},"producedByIdentityKeys":{"codex":"acct"}}
        """
        UserDefaults(suiteName: name)!.set(Data(json.utf8), forKey: "snapshots")

        let loaded = cache(name, lockURL()).loadSnapshots(providerIDs: ["codex"])

        XCTAssertEqual(loaded["codex"]?.refreshedAt, OpenUsageISO8601.date(from: "2027-01-15T08:00:00.000Z"))
    }

    private func used(_ line: MetricLine) -> Double? {
        if case .progress(_, let used, _, _, _, _, _, _) = line { return used }
        return nil
    }
}
