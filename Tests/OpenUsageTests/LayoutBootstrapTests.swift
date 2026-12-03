import XCTest
@testable import OpenUsage

@MainActor
final class LayoutBootstrapTests: XCTestCase {
    func testFreshInstallUsesCurrentDefaults() {
        let (persistence, _) = makePersistence("Fresh")

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session", "claude.weekly"])
        XCTAssertEqual(state.pinnedMetricIDs, ["claude.session"])
        XCTAssertEqual(state.expandedMetricIDs, ["claude.weekly"])
        XCTAssertEqual(state.seededDefaultsToPersist, ["claude.session", "claude.weekly"])
        XCTAssertTrue(state.shouldPersistExpanded)
        XCTAssertTrue(state.shouldPersistExpandOnEnable)
        XCTAssertFalse(state.shouldPersistPlaced)
    }

    func testExistingLayoutUsesLegacyBaselineWithoutRestoringRemovedMetric() {
        let (persistence, _) = makePersistence("ExistingBaseline")
        persistence.savePlaced([PlacedWidget(descriptorID: "claude.session")])

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session"])
        XCTAssertFalse(state.expandedMetricIDs.contains("claude.weekly"))
        XCTAssertFalse(state.shouldPersistExpanded)
        XCTAssertTrue(state.shouldPersistExpandOnEnable)
        XCTAssertFalse(state.shouldPersistPlaced)
        XCTAssertEqual(state.seededDefaultsToPersist, ["claude.session", "claude.weekly"])
    }

    func testPreviouslySeededMetricStaysOffWhenUserDisabledIt() {
        let (persistence, _) = makePersistence("UserDisabled")
        persistence.savePlaced([PlacedWidget(descriptorID: "claude.session")])
        persistence.saveSeededDefaults(["claude.session", "claude.weekly"])

        let state = LayoutBootstrap.load(
            registry: .mock,
            persistence: persistence,
            defaults: makeDefaultSet()
        )

        XCTAssertEqual(state.placed.map(\.descriptorID), ["claude.session"])
        XCTAssertFalse(state.shouldPersistPlaced)
        XCTAssertNil(state.seededDefaultsToPersist)
    }

    private func makeDefaultSet() -> LayoutDefaultSet {
        LayoutDefaultSet(
            metricIDs: ["claude.session", "claude.weekly"],
            migrationBaselineMetricIDs: ["claude.session", "claude.weekly"],
            pinnedMetricIDs: ["claude.session"],
            expandedMetricIDs: ["claude.weekly"]
        )
    }

    private func makePersistence(_ name: String) -> (LayoutPersistence, UserDefaults) {
        let suite = "OpenUsageTests.LayoutBootstrap.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (LayoutPersistence(defaults: defaults, storageKey: "layout"), defaults)
    }
}

/// A card can be missing for a launch (signed out, account discovery skipped) and come back. The
/// seed marker must remember its defaults meanwhile, or the user's removal of one is undone.
@MainActor
final class LayoutBootstrapCardReturnTests: XCTestCase {
    private func registry(_ ids: [String]) -> WidgetRegistry {
        let providers = ids.map { Provider(id: $0, displayName: $0, icon: .providerMark($0)) }
        return WidgetRegistry(
            providers: providers,
            descriptors: providers.map { WidgetDescriptor.percent(id: "\($0.id).session", provider: $0, title: "Session") }
        )
    }

    func testRemovedDefaultMetricStaysOffAfterItsCardLeavesAndReturns() {
        let suite = "OpenUsageTests.LayoutBootstrap.CardReturn.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let make: ([String]) -> LayoutStore = { ids in
            LayoutStore(
                registry: self.registry(ids), defaults: defaults, storageKey: "layout",
                defaultMetricIDs: ["a.session", "b.session"], migrationBaselineMetricIDs: ["a.session", "b.session"],
                defaultPinnedMetricIDs: [], defaultExpandedMetricIDs: []
            )
        }

        let first = make(["a", "b"])
        first.remove(try! XCTUnwrap(first.placed.first { $0.descriptorID == "b.session" }).id)
        XCTAssertEqual(first.placed.map(\.descriptorID), ["a.session"])

        _ = make(["a"])

        let third = make(["a", "b"])
        XCTAssertEqual(third.placed.map(\.descriptorID), ["a.session"], "B's metric was turned off by the user")
    }
}
