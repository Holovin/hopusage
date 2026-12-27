import AppKit
import SwiftUI
import XCTest
@testable import OpenUsage

/// The footer's one-second clock runs only while the popover is on screen. The view tree survives a
/// close, so a clock left mounted would lay out the hidden panel every second.
@MainActor
final class PopoverFooterClockTests: XCTestCase {
    @Observable @MainActor
    final class Screen {
        var popoverShown = false
    }

    /// The footer pinned and given the flag the way `DashboardView` does it.
    private struct Harness: View {
        let screen: Screen
        let layout: LayoutStore
        let dataStore: WidgetDataStore

        var body: some View {
            ScrollView { Color.clear.frame(height: 100) }
                .pinnedFooter(spacing: 0) {
                    PopoverFooter(
                        screen: .dashboard, layout: layout, dataStore: dataStore, horizontalPadding: 10
                    ) { _, _ in }
                }
                .frame(width: 320, height: 200)
                .environment(\.popoverIsVisible, screen.popoverShown)
        }
    }

    private final class CountingHost: NSHostingView<Harness> {
        var layouts = 0
        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    /// The real footer in a window that is never shown.
    private func mount(_ screen: Screen) -> CountingHost {
        let suite = "PopoverFooterClockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let registry = WidgetRegistry(providers: [], descriptors: [])
        let dataStore = WidgetDataStore(
            registry: registry, providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "s"), defaults: defaults
        )
        let host = CountingHost(rootView: Harness(
            screen: screen, layout: LayoutStore(registry: registry, defaults: defaults), dataStore: dataStore
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        addTeardownBlock { @MainActor in window.contentView = nil }
        return host
    }

    private func run(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Whether 2.5 seconds pass without a layout. A busy machine can deliver the last updates late, so a
    /// few tries are allowed; a running clock lays out in every one of them.
    private func layoutsStop(_ host: CountingHost) -> Bool {
        for _ in 0..<4 {
            host.layouts = 0
            run(2.5)
            if host.layouts == 0 { return true }
        }
        return false
    }

    func testAHiddenFooterDoesNotLayOut() {
        XCTAssertTrue(layoutsStop(mount(Screen())))
    }

    func testAnOpenFooterTicksAndStopsAfterTheClose() {
        let screen = Screen()
        let host = mount(screen)
        XCTAssertTrue(layoutsStop(host))

        screen.popoverShown = true
        run(0.5)
        host.layouts = 0
        let deadline = Date().addingTimeInterval(20)
        while host.layouts < 2, Date() < deadline { run(0.1) }
        XCTAssertGreaterThanOrEqual(host.layouts, 2)

        screen.popoverShown = false
        XCTAssertTrue(layoutsStop(host))
    }

    private final class Times {
        var shown: [Date] = []
    }

    private struct ClockHarness: View {
        let screen: Screen
        let times: Times

        var body: some View {
            FooterClock { now in
                times.shown.append(now)
                return Text(now, style: .time)
            }
            .environment(\.popoverIsVisible, screen.popoverShown)
        }
    }

    /// Opening lays the panel out before it is ordered in, so that pass must already show the current time.
    func testTheFirstLayoutAfterOpeningShowsTheCurrentTime() throws {
        let screen = Screen()
        let times = Times()
        let host = NSHostingView(rootView: ClockHarness(screen: screen, times: times))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
        host.layoutSubtreeIfNeeded()
        run(1.2)
        times.shown = []

        let opened = Date()
        screen.popoverShown = true
        host.layoutSubtreeIfNeeded()

        XCTAssertGreaterThanOrEqual(try XCTUnwrap(times.shown.first), opened)
    }
}
