import XCTest
@testable import OpenUsage

/// The footer's "Next update in …" is the scheduler's next pass. A manual ⌘R a minute before the
/// timed pass must not bring back a promise of a full interval.
@MainActor
final class FooterNextRefreshTests: XCTestCase {
    private final class Stub: ProviderRuntime {
        let provider = Provider(id: "stub", displayName: "Stub", icon: .providerMark("stub"))
        let widgetDescriptors: [WidgetDescriptor] = []
        func hasLocalCredentials() async -> Bool { true }
        func refresh() async -> ProviderSnapshot {
            ProviderSnapshot.make(provider: provider, plan: nil, lines: [], refreshedAt: Date())
        }
    }

    private func store() -> WidgetDataStore {
        let suite = "FooterNextRefreshTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let stub = Stub()
        return WidgetDataStore(
            registry: WidgetRegistry(providers: [stub.provider], descriptors: []), providers: [stub],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "s"), defaults: defaults
        )
    }

    func testManualRefreshAMinuteBeforeTheTimedPassStillShowsOneMinute() async {
        let dataStore = store()
        let start = Date()
        // The loop just went to sleep until its next pass, due in 60 s.
        dataStore.nextScheduledRefreshAt = start.addingTimeInterval(60)

        await dataStore.refreshOnUserRequest()

        XCTAssertEqual(PopoverFooter.nextUpdateText(dataStore: dataStore, now: start), "Next update in 1m")
        XCTAssertEqual(PopoverFooter.nextUpdateText(dataStore: dataStore, now: start.addingTimeInterval(45)), "Next update in 15s")
    }

    /// Fork: the footer reads how long ago the last pass finished.
    func testLastUpdateTextCountsUpFromTheLastPass() {
        let last = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(PopoverFooter.lastUpdateText(lastRefreshAt: nil, now: last), "Not updated yet")
        XCTAssertEqual(PopoverFooter.lastUpdateText(lastRefreshAt: last, now: last.addingTimeInterval(40)), "Last updated just now")
        XCTAssertEqual(PopoverFooter.lastUpdateText(lastRefreshAt: last, now: last.addingTimeInterval(3 * 60 + 5)), "Last updated 3m ago")
        XCTAssertEqual(PopoverFooter.lastUpdateText(lastRefreshAt: last, now: last.addingTimeInterval(125 * 60)), "Last updated 2h 5m ago")
    }

    func testTheLoopStampsItsNextPassFromItsOwnClock() async {
        let dataStore = store()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        var waited: [TimeInterval] = []

        await AppContainer.runPeriodicRefresh(
            dataStore: dataStore, interval: { 300 }, now: { clock }, afterPass: {},
            wait: { interval in
                waited.append(interval)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        )

        XCTAssertEqual(waited, [300])
        XCTAssertEqual(dataStore.nextScheduledRefreshAt, clock.addingTimeInterval(300))
    }
}
