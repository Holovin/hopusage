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

/// Re-review of item 22: while a card is missing for one launch, editing another card rewrites the
/// saved layout. The missing card's enabled, On Demand and pinned metrics must survive that write.
@MainActor
final class LayoutDormantCardTests: XCTestCase {
    private func registry(_ ids: [String]) -> WidgetRegistry {
        let providers = ids.map { Provider(id: $0, displayName: $0, icon: .providerMark($0)) }
        return WidgetRegistry(
            providers: providers,
            descriptors: providers.flatMap { provider in
                ["session", "weekly", "extra"].map {
                    WidgetDescriptor.percent(id: "\(provider.id).\($0)", provider: provider, title: $0.capitalized)
                }
            }
        )
    }

    func testMissingCardKeepsItsSettingsWhenAnotherCardIsEditedMeanwhile() throws {
        let suite = "OpenUsageTests.LayoutDormantCard.\(UUID().uuidString)"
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
        first.add("b.extra")
        first.add("b.weekly")
        first.setPinned(true, for: "b.extra")
        first.expandedMetricIDs.insert("b.weekly")
        first.persistExpanded()
        _ = first.reorderMetric(dragged: "b.extra", target: "b.session", in: "b")
        first.persistMetricOrder()
        let bPlaced = Set(first.placed.map(\.descriptorID).filter { $0.hasPrefix("b.") })
        let bOrder = first.metricOrder(for: "b")

        // B is missing; A is edited on this launch (enable, pin, move below the caret, reorder).
        let middle = make(["a"])
        middle.add("a.weekly")
        middle.setPinned(true, for: "a.weekly")
        middle.expandedMetricIDs.insert("a.session")
        middle.persistExpanded()
        _ = middle.reorderMetric(dragged: "a.weekly", target: "a.session", in: "a")
        middle.persistMetricOrder()
        let aOrder = middle.metricOrder(for: "a")

        let third = make(["a", "b"])
        XCTAssertEqual(Set(third.placed.map(\.descriptorID).filter { $0.hasPrefix("b.") }), bPlaced, "B's enabled metrics")
        XCTAssertTrue(third.isPinned("b.extra"), "B's pinned metric")
        XCTAssertTrue(third.expandedMetricIDs.contains("b.weekly"), "B's On Demand metric")
        XCTAssertEqual(third.metricOrder(for: "b"), bOrder, "B's metric order")
        // A's edits from the middle launch are kept too.
        XCTAssertTrue(third.placed.contains { $0.descriptorID == "a.weekly" })
        XCTAssertTrue(third.isPinned("a.weekly"))
        XCTAssertTrue(third.expandedMetricIDs.contains("a.session"))
        XCTAssertEqual(third.metricOrder(for: "a"), aOrder)
    }

    func testRetiredMetricOfAPresentCardIsStillDropped() {
        let suite = "OpenUsageTests.LayoutDormantCard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try! JSONEncoder().encode([PlacedWidget(descriptorID: "a.retired"), PlacedWidget(descriptorID: "a.session")]), forKey: "layout")
        defaults.set(["a.retired"], forKey: "layout.menuBarPins")

        let store = LayoutStore(
            registry: registry(["a"]), defaults: defaults, storageKey: "layout",
            defaultMetricIDs: ["a.session"], migrationBaselineMetricIDs: ["a.session"],
            defaultPinnedMetricIDs: [], defaultExpandedMetricIDs: []
        )
        store.add("a.weekly")
        store.persistPins()

        let saved = try! JSONDecoder().decode([PlacedWidget].self, from: defaults.data(forKey: "layout")!)
        XCTAssertFalse(saved.contains { $0.descriptorID == "a.retired" })
        XCTAssertEqual(defaults.stringArray(forKey: "layout.menuBarPins"), [])
    }
}
