import XCTest
@testable import OpenUsage

/// Fork: Codex's Rate Limit Resets and Extra Usage rows leave the card at zero while their metrics
/// stay enabled.
@MainActor
final class ZeroRowsTests: XCTestCase {
    private let creditsID = "codex.credits"
    private let resetsID = "codex.rateLimitResets"
    private let todayID = "codex.today"

    /// Runs on the real Codex descriptors. Today always reads zero, so every case also shows that a
    /// row without the opt-in stays at zero.
    private func shownIDs(
        credits: Double?, resets: Double?, expandedIDs: [String] = []
    ) async throws -> (always: [String], expanded: [String]) {
        let codex = CodexProvider()
        let provider = codex.provider
        let metricIDs = [creditsID, resetsID, todayID]
        let descriptors = codex.widgetDescriptors.filter { metricIDs.contains($0.id) }
        var lines: [MetricLine] = [
            .values(label: "Today", values: [MetricValue(number: 0, kind: .dollars)])
        ]
        if let credits {
            lines.append(.values(label: "Credits", values: CodexUsageMapper.creditValues(remaining: credits)))
        }
        if let resets {
            lines.append(.values(
                label: "Rate Limit Resets",
                values: [MetricValue(number: resets, kind: .count, label: "available")]
            ))
        }
        let registry = WidgetRegistry(providers: [provider], descriptors: descriptors)
        let suite = "ZeroRowsTests-\(UUID().uuidString)"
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
        let group = try XCTUnwrap(layout.displayGroups.first).hidingZeroRows(layout: layout, dataStore: data)
        for id in metricIDs {
            XCTAssertTrue(layout.isMetricEnabled(id), "hiding a row must not switch \(id) off")
        }
        return (group.alwaysShownWidgets.map(\.descriptorID), group.expandedWidgets.map(\.descriptorID))
    }

    func testResetsRowIsHiddenAtZeroOnly() async throws {
        let empty = try await shownIDs(credits: 10, resets: 0)
        XCTAssertEqual(empty.always, [creditsID, todayID])
        let one = try await shownIDs(credits: 10, resets: 1)
        XCTAssertEqual(one.always, [creditsID, resetsID, todayID])
    }

    func testExtraUsageRowIsHiddenAtZeroOnly() async throws {
        let empty = try await shownIDs(credits: 0, resets: 1)
        XCTAssertEqual(empty.always, [resetsID, todayID])
        let one = try await shownIDs(credits: 1, resets: 1)
        XCTAssertEqual(one.always, [creditsID, resetsID, todayID])
    }

    func testUnknownValuesKeepTheirRows() async throws {
        let shown = try await shownIDs(credits: nil, resets: nil)
        XCTAssertEqual(shown.always, [creditsID, resetsID, todayID])
    }

    func testCardHasNoOnDemandRowsWhenAllOfThemAreHidden() async throws {
        let shown = try await shownIDs(credits: 0, resets: 0, expandedIDs: [creditsID, resetsID])
        XCTAssertEqual(shown.always, [todayID])
        XCTAssertTrue(shown.expanded.isEmpty, "the caret must not open onto nothing")
    }

    func testOnDemandRowsArePromotedWhenAllVisibleOnesAreHidden() async throws {
        let shown = try await shownIDs(credits: 0, resets: 0, expandedIDs: [todayID])
        XCTAssertEqual(shown.always, [todayID])
        XCTAssertTrue(shown.expanded.isEmpty)
    }

    func testClaudeHidesResetsButNotExtraUsageAtZero() {
        let hidden = ClaudeProvider().widgetDescriptors.filter(\.sample.hidesRowAtZero).map(\.id)
        XCTAssertEqual(hidden, ["claude.rateLimitResets"])
    }
}
