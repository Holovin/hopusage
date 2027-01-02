import XCTest
@testable import OpenUsage

/// Changing an API key or another fetch-time setting while a refresh is in flight: the in-flight answer
/// was fetched for the old value and must not be published, and exactly one refresh follows for the
/// value that is current when the in-flight one ends.
@MainActor
final class SettingsChangeRefreshTests: XCTestCase {
    private final class GatedRuntime: ProviderRuntime {
        let provider = Provider(id: "openai-api", displayName: "OpenAI API", icon: .providerMark("openai"))
        let widgetDescriptors: [WidgetDescriptor] = []
        /// The setting the provider reads at fetch time; nil is a deleted key.
        var setting: String?
        var holdNext = false
        var gate: CheckedContinuation<Void, Never>?
        var fetched: [String?] = []

        func refresh() async -> ProviderSnapshot {
            let seen = setting
            fetched.append(seen)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { gate = $0 }
            }
            guard let seen else {
                return ProviderSnapshot(
                    providerID: provider.id, displayName: provider.displayName,
                    lines: [.badge(label: "Error", text: "No API key", colorHex: "#ef4444")], refreshedAt: Date()
                )
            }
            return ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName, plan: seen,
                lines: [.text(label: "Spend", value: seen)], refreshedAt: Date()
            )
        }

        func hasLocalCredentials() async -> Bool { true }
    }

    private func makeStore(_ runtime: GatedRuntime) -> WidgetDataStore {
        let suite = "SettingsChangeRefreshTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: []),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )
    }

    /// Starts a refresh for the runtime's current setting and returns once it is parked mid-fetch.
    private func startHeldRefresh(_ store: WidgetDataStore, _ runtime: GatedRuntime) async -> Task<WidgetDataStore.RefreshOutcome, Never> {
        runtime.holdNext = true
        let task = Task { await store.refresh(providerID: runtime.provider.id, force: true) }
        while runtime.gate == nil { await Task.yield() }
        return task
    }

    private func release(_ runtime: GatedRuntime) {
        runtime.gate?.resume()
        runtime.gate = nil
    }

    func testReplacingTheKeyMidRefreshPublishesOnlyTheNewKeysResult() async {
        let runtime = GatedRuntime()
        runtime.setting = "old-key"
        let store = makeStore(runtime)
        let inFlight = await startHeldRefresh(store, runtime)

        runtime.setting = "new-key"
        let followUp = store.refreshAfterSettingsChange(providerID: runtime.provider.id)
        release(runtime)
        _ = await inFlight.value
        await followUp.value

        XCTAssertEqual(store.localSnapshots[runtime.provider.id]?.plan, "new-key")
        XCTAssertEqual(runtime.fetched, ["old-key", "new-key"])
    }

    func testDeletingTheKeyMidRefreshDoesNotPublishTheOldKeysResult() async {
        let runtime = GatedRuntime()
        runtime.setting = "old-key"
        let store = makeStore(runtime)
        let inFlight = await startHeldRefresh(store, runtime)

        runtime.setting = nil
        let followUp = store.refreshAfterSettingsChange(providerID: runtime.provider.id)
        release(runtime)
        _ = await inFlight.value
        await followUp.value

        XCTAssertNil(store.localSnapshots[runtime.provider.id], "the deleted key's answer must not appear")
        XCTAssertEqual(store.providerErrors[runtime.provider.id], "No API key")
    }

    func testRapidPeriodChangesCollapseIntoOneRefreshForTheLastValue() async {
        let runtime = GatedRuntime()
        runtime.setting = "day 1"
        let store = makeStore(runtime)
        let inFlight = await startHeldRefresh(store, runtime)

        var followUps: [Task<Void, Never>] = []
        for day in ["day 5", "day 12", "day 20"] {
            runtime.setting = day
            followUps.append(store.refreshAfterSettingsChange(providerID: runtime.provider.id))
        }
        release(runtime)
        _ = await inFlight.value
        for task in followUps { await task.value }

        XCTAssertEqual(store.localSnapshots[runtime.provider.id]?.plan, "day 20")
        XCTAssertEqual(runtime.fetched, ["day 1", "day 20"], "one follow-up, for the latest value")
    }
}
