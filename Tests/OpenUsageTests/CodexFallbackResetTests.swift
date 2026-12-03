import XCTest
@testable import OpenUsage

/// Reset All Settings puts the Fallback Model back to None, and the Codex totals estimated with it
/// are recalculated without it rather than waiting for the next timed pass.
@MainActor
final class CodexFallbackResetTests: XCTestCase {
    private final class FallbackEcho: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor] = []
        let defaults: UserDefaults

        init(_ id: String, defaults: UserDefaults) {
            provider = Provider(id: id, displayName: "Codex", icon: .providerMark("codex"))
            self.defaults = defaults
        }

        func hasLocalCredentials() async -> Bool { true }

        /// Stands in for the spend total: priced with the fallback, or not.
        func refresh() async -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName,
                plan: CodexFallbackModelSetting.current(defaults: defaults) ?? "none",
                lines: [.text(label: "Plan", value: "x")], refreshedAt: Date()
            )
        }
    }

    func testResetReturnsToNoneAndRecalculatesEveryCodexCard() async {
        let suite = "CodexFallbackResetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gpt-5.6-sol", forKey: CodexFallbackModelSetting.key)
        let cards = [FallbackEcho("codex", defaults: defaults), FallbackEcho("codex@b2", defaults: defaults)]
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: cards.map(\.provider), descriptors: []),
            providers: cards, cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "s", ttl: 600),
            defaults: defaults
        )
        for card in cards { await store.refresh(providerID: card.provider.id, force: true) }
        XCTAssertEqual(store.localSnapshots["codex"]?.plan, "gpt-5.6-sol", "precondition")

        for task in CodexFallbackModelSetting.reset(defaults: defaults, dataStore: store, cardIDs: cards.map(\.provider.id)) {
            await task.value
        }

        XCTAssertNil(defaults.object(forKey: CodexFallbackModelSetting.key))
        XCTAssertNil(CodexFallbackModelSetting.current(defaults: defaults))
        XCTAssertEqual(store.localSnapshots["codex"]?.plan, "none")
        XCTAssertEqual(store.localSnapshots["codex@b2"]?.plan, "none")
    }
}
