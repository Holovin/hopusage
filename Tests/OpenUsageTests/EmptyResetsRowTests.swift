import XCTest
@testable import OpenUsage

/// Fork: the Rate Limit Resets row leaves the card at zero resets while its metric stays enabled.
@MainActor
final class EmptyResetsRowTests: XCTestCase {
    private let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
    private let resetsID = "codex.rateLimitResets"

    private func makeStores(
        resets: Double?, metricIDs: [String], expandedIDs: [String]
    ) async -> (layout: LayoutStore, data: WidgetDataStore) {
        let descriptors: [WidgetDescriptor] = [
            .values(id: "codex.credits", provider: provider, title: "Credits", metricLabel: "Credits"),
            .values(id: resetsID, provider: provider, title: "Rate Limit Resets",
                    metricLabel: "Rate Limit Resets", traySuffix: "resets", showsResetExpiries: true)
        ]
        // Credits also reads zero, so the tests show that only the resets row hides at zero.
        var lines: [MetricLine] = [
            .values(label: "Credits", values: [MetricValue(number: 0, kind: .count, label: "credits")])
        ]
        if let resets {
            lines.append(.values(
                label: "Rate Limit Resets",
                values: [MetricValue(number: resets, kind: .count, label: "available")]
            ))
        }
        let registry = WidgetRegistry(providers: [provider], descriptors: descriptors)
        let suite = "EmptyResetsRowTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let runtime = TestProviderRuntime(
            provider: provider, descriptors: descriptors,
            snapshot: ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: lines)
        )
        let data = WidgetDataStore(
            registry: registry, providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() }),
            defaults: defaults
        )
        await data.refreshAll()
        let layout = LayoutStore(
            registry: registry, defaults: defaults, storageKey: "layout",
            defaultMetricIDs: metricIDs, defaultExpandedMetricIDs: expandedIDs
        )
        return (layout, data)
    }

    private func shownIDs(
        resets: Double?, metricIDs: [String] = ["codex.credits", "codex.rateLimitResets"], expandedIDs: [String] = []
    ) async throws -> (always: [String], expanded: [String]) {
        let stores = await makeStores(resets: resets, metricIDs: metricIDs, expandedIDs: expandedIDs)
        let group = try XCTUnwrap(stores.layout.displayGroups.first)
            .hidingEmptyResets(layout: stores.layout, dataStore: stores.data)
        XCTAssertTrue(stores.layout.isMetricEnabled(resetsID), "hiding the row must not switch the metric off")
        return (group.alwaysShownWidgets.map(\.descriptorID), group.expandedWidgets.map(\.descriptorID))
    }

    func testRowIsHiddenAtZeroAndShownWithAReset() async throws {
        let empty = try await shownIDs(resets: 0)
        XCTAssertEqual(empty.always, ["codex.credits"])
        let one = try await shownIDs(resets: 1)
        XCTAssertEqual(one.always, ["codex.credits", resetsID])
    }

    func testAnUnknownCountKeepsTheRow() async throws {
        let shown = try await shownIDs(resets: nil)
        XCTAssertEqual(shown.always, ["codex.credits", resetsID])
    }

    func testCardHasNoOnDemandRowsWhenTheEmptyResetsRowWasTheOnlyOne() async throws {
        let shown = try await shownIDs(resets: 0, expandedIDs: [resetsID])
        XCTAssertEqual(shown.always, ["codex.credits"])
        XCTAssertTrue(shown.expanded.isEmpty, "the caret must not open onto nothing")
    }

    func testOnDemandRowsArePromotedWhenTheEmptyResetsRowWasTheOnlyVisibleOne() async throws {
        let shown = try await shownIDs(resets: 0, expandedIDs: ["codex.credits"])
        XCTAssertEqual(shown.always, ["codex.credits"])
        XCTAssertTrue(shown.expanded.isEmpty)
    }
}
