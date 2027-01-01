import AppKit
import SwiftUI
import XCTest
@testable import OpenUsage

/// What moving the pointer and scrolling cost the dashboard list. Counts evaluations, never time.
@MainActor
final class DashboardListInvalidationTests: XCTestCase {
    private final class Counts {
        /// Every provider header reads the store's clock, so this moves with each pass over the list.
        var clockReads = 0
        var clock = Date()
        var frameIDs: Set<String> = []
    }

    @MainActor @Observable
    final class Party {
        var isOn = false
    }

    /// Reads the flag outside the list, so turning it on redraws only the views that use it.
    private struct PartySwitch: ViewModifier {
        let party: Party

        func body(content: Content) -> some View {
            content.environment(\.popoverPartyMode, party.isOn)
        }
    }

    private struct Harness: View {
        let enablement: ProviderEnablementStore
        let layout: LayoutStore
        let dataStore: WidgetDataStore
        let counts: Counts
        let hoveredCard: HoveredCard
        let party: Party
        @State private var lift: ReorderLift?

        var body: some View {
            WidgetGroupedListView(
                groups: layout.displayGroups, enablement: enablement, reorderSpaceName: "test",
                reorderLift: $lift, hoveredCard: hoveredCard
            )
                .frame(width: 320, height: 400, alignment: .top)
                .coordinateSpace(name: "test")
                .onPreferenceChange(ReorderFramePreferenceKey.self) { counts.frameIDs = Set($0.keys) }
                .modifier(PartySwitch(party: party))
                .environment(layout)
                .environment(dataStore)
        }
    }

    private struct Page {
        let host: NSHostingView<Harness>
        let dataStore: WidgetDataStore
        let counts: Counts
        let hoveredCard: HoveredCard
        let party: Party
    }

    /// The real list with two cards, the first one expanded, in a window that is never shown.
    private func mount() -> Page {
        let suite = "DashboardListInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let providers = ["one", "two"].map { Provider(id: $0, displayName: $0, icon: .providerMark("codex")) }
        let descriptors = providers.flatMap { provider in
            ["session", "weekly"].map {
                WidgetDescriptor.percent(id: "\(provider.id).\($0)", provider: provider, title: $0)
            }
        }
        let registry = WidgetRegistry(providers: providers, descriptors: descriptors)
        let layout = LayoutStore(
            registry: registry, defaults: defaults, defaultMetricIDs: descriptors.map(\.id),
            defaultPinnedMetricIDs: [], defaultExpandedMetricIDs: ["one.weekly", "two.weekly"]
        )
        _ = layout.setProviderExpanded(true, for: "one")
        let counts = Counts()
        let hoveredCard = HoveredCard()
        let party = Party()
        let dataStore = WidgetDataStore(
            registry: registry, providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "s"), defaults: defaults,
            now: { counts.clockReads += 1; return counts.clock }
        )
        for provider in providers {
            dataStore.snapshots[provider.id] = ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName,
                lines: ["session", "weekly"].map {
                    .progress(label: $0, used: 40, limit: 100, format: .percent, resetsAt: nil, periodDurationMs: nil)
                },
                refreshedAt: counts.clock
            )
        }
        let host = NSHostingView(rootView: Harness(
            enablement: ProviderEnablementStore(defaults: defaults), layout: layout, dataStore: dataStore,
            counts: counts, hoveredCard: hoveredCard, party: party
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { @MainActor in window.contentView = nil }
        settle(host)
        return Page(host: host, dataStore: dataStore, counts: counts, hoveredCard: hoveredCard, party: party)
    }

    /// Runs the page for half a second, and longer on a busy machine if `done` doesn't hold yet.
    private func settle(_ host: NSView, until done: () -> Bool = { true }) {
        let deadline = Date().addingTimeInterval(20)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        } while !done() && Date() < deadline
    }

    private func pixels(_ view: NSView) -> Data {
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        return Data(bytes: image.bitmapData!, count: image.bytesPerRow * image.pixelsHigh)
    }

    /// A window that is never shown gets no hover events, so the test sets the hovered card itself.
    func testHoveringACardShowsItsCaretWithoutRebuildingTheList() {
        let page = mount()
        let resting = pixels(page.host)
        XCTAssertGreaterThan(page.counts.clockReads, 0)

        page.counts.clockReads = 0
        page.hoveredCard.id = "one"
        settle(page.host, until: { pixels(page.host) != resting })
        XCTAssertNotEqual(pixels(page.host), resting, "the caret did not appear")
        XCTAssertEqual(page.counts.clockReads, 0, "hovering rebuilt the whole list")

        page.hoveredCard.id = nil
        settle(page.host, until: { pixels(page.host) == resting })
        XCTAssertEqual(pixels(page.host), resting, "the caret did not go away")
        XCTAssertEqual(page.counts.clockReads, 0, "hovering rebuilt the whole list")

        // The counter does see a rebuild.
        page.dataStore.snapshots["one"]?.plan = "Pro"
        settle(page.host, until: { page.counts.clockReads > 0 })
        XCTAssertGreaterThan(page.counts.clockReads, 0)
    }

    /// Nothing redraws the list while data ages, so a header has to work out the age whenever it redraws on
    /// its own. In the app hovering it does that; here party mode does, which the headers read and the list
    /// doesn't.
    func testAHeaderRedrawingOnItsOwnShowsThatItsDataHasAged() {
        let page = mount()
        let fresh = pixels(page.host)

        page.counts.clock += WidgetDataStore.stalenessThreshold + 60
        page.counts.clockReads = 0
        page.party.isOn = true
        settle(page.host, until: { page.counts.clockReads > 0 })
        XCTAssertGreaterThan(page.counts.clockReads, 0, "the header kept the old age")

        // With the party over, only the tag is left.
        page.party.isOn = false
        settle(page.host)
        XCTAssertNotEqual(pixels(page.host), fresh, "the Outdated tag did not appear")
    }

    /// Dragging rows is switched off on the dashboard, so only the provider sections report frames.
    func testOnlyProviderSectionsReportTheirFrames() {
        XCTAssertEqual(mount().counts.frameIDs, ["one", "two"])
    }
}
