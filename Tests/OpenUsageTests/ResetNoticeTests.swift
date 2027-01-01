import AppKit
import SwiftUI
import XCTest
@testable import OpenUsage

/// Fork: "• Reset was 14:20" on a card — shown after an early server reset, kept until the user has
/// seen it and a reset limit is in use again.
@MainActor
final class ResetNoticeTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let minute: TimeInterval = 60
    private let day: TimeInterval = 24 * 3600
    private var defaults: UserDefaults!

    override func setUp() async throws {
        let suite = "ResetNoticeTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    /// One reading `after` seconds from the start; the weekly window resets at `resetsIn` from the start.
    private func observe(
        _ store: ResetNoticeStore, after: TimeInterval, weekly: Double, session: Double = 0,
        resetsIn: TimeInterval? = nil, account: String? = "a", card: String = "codex",
        shown: Set<String> = ["Session", "Weekly"], deferPersistence: Bool = false
    ) {
        let weeklyReset = start.addingTimeInterval(resetsIn ?? 3 * day)
        store.observe(
            ProviderSnapshot(
                providerID: card, displayName: "Codex",
                lines: [
                    .progress(label: "Session", used: session, limit: 100, format: .percent,
                              resetsAt: start.addingTimeInterval(4 * 3600), periodDurationMs: 5 * 3600 * 1000),
                    .progress(label: "Weekly", used: weekly, limit: 100, format: .percent,
                              resetsAt: weeklyReset, periodDurationMs: Int(7 * day) * 1000)
                ],
                refreshedAt: start.addingTimeInterval(after)
            ),
            providerID: card, account: account, shownLimits: shown, deferPersistence: deferPersistence
        )
    }

    private func storeWithNotice() throws -> (ResetNoticeStore, ResetNoticeStore.Notice) {
        let store = ResetNoticeStore(defaults: defaults)
        observe(store, after: 0, weekly: 100)
        XCTAssertNil(store.notice(for: "codex"))
        observe(store, after: 5 * minute, weekly: 0)
        return (store, try XCTUnwrap(store.notice(for: "codex")))
    }

    func testBatchPublishesImmediatelyButPersistsAllCardsAtTheFlush() {
        let store = ResetNoticeStore(defaults: defaults)
        for id in ["codex", "claude"] {
            observe(store, after: 0, weekly: 100, card: id, deferPersistence: true)
            observe(store, after: 60, weekly: 0, card: id, deferPersistence: true)
            XCTAssertNotNil(store.notice(for: id))
        }
        XCTAssertNil(defaults.data(forKey: "resetNotices"))
        store.persistPending()
        let loaded = ResetNoticeStore(defaults: defaults)
        for id in ["codex", "claude"] {
            XCTAssertEqual(loaded.notice(for: id), store.notice(for: id))
        }
    }

    func testAnUnseenNoticeOutlivesUsageAndARelaunch() throws {
        let (store, notice) = try storeWithNotice()
        XCTAssertEqual(notice.at, start.addingTimeInterval(5 * minute))
        XCTAssertEqual(notice.limits, ["Weekly"])
        observe(store, after: 10 * minute, weekly: 20)
        XCTAssertEqual(store.notice(for: "codex"), notice)
        XCTAssertEqual(ResetNoticeStore(defaults: defaults).notice(for: "codex"), notice)
    }

    func testASeenNoticeStaysAtZeroAndGoesOnceTheLimitIsUsed() throws {
        let (store, notice) = try storeWithNotice()
        store.markSeen(notice, for: "codex")
        observe(store, after: 10 * minute, weekly: 0)
        XCTAssertNotNil(store.notice(for: "codex"))
        // Another limit's usage is not the reset one's.
        observe(store, after: 15 * minute, weekly: 0, session: 5)
        XCTAssertNotNil(store.notice(for: "codex"))
        observe(store, after: 20 * minute, weekly: 1, session: 8)
        XCTAssertNil(store.notice(for: "codex"))
        XCTAssertNil(ResetNoticeStore(defaults: defaults).notice(for: "codex"))
    }

    func testSeeingANoticeWhoseLimitIsAlreadyInUseRemovesIt() throws {
        let (store, notice) = try storeWithNotice()
        observe(store, after: 10 * minute, weekly: 3)
        store.markSeen(notice, for: "codex")
        XCTAssertNil(store.notice(for: "codex"))
    }

    func testANewResetAfterASeenOneIsUnseenAgain() throws {
        let (store, notice) = try storeWithNotice()
        observe(store, after: 10 * minute, weekly: 40)
        store.markSeen(notice, for: "codex")
        observe(store, after: 15 * minute, weekly: 0)
        let second = try XCTUnwrap(store.notice(for: "codex"))
        XCTAssertFalse(second.seen)
        // A late report about the first one doesn't count for the second.
        store.markSeen(notice, for: "codex")
        XCTAssertEqual(store.notice(for: "codex")?.seen, false)
    }

    func testTheScheduledResetAndAMovedResetTimeShowNothing() {
        let store = ResetNoticeStore(defaults: defaults)
        observe(store, after: 0, weekly: 100, resetsIn: 2 * minute)
        observe(store, after: 5 * minute, weekly: 0, resetsIn: 7 * day)
        XCTAssertNil(store.notice(for: "codex"))
        observe(store, after: 10 * minute, weekly: 10, resetsIn: 7 * day)
        observe(store, after: 15 * minute, weekly: 10, resetsIn: 5 * day)
        XCTAssertNil(store.notice(for: "codex"))
    }

    func testAnotherAccountStartsOver() throws {
        let (store, _) = try storeWithNotice()
        observe(store, after: 10 * minute, weekly: 50, account: "b")
        XCTAssertNil(store.notice(for: "codex"))
        observe(store, after: 15 * minute, weekly: 5, account: "a")
        XCTAssertNil(store.notice(for: "codex"))
    }

    func testAResetFoundAfterSleepTakesTheNewWindowsStart() throws {
        let store = ResetNoticeStore(defaults: defaults)
        observe(store, after: 0, weekly: 100)
        observe(store, after: 10 * 3600, weekly: 0, resetsIn: 7 * day + 2 * 3600)
        XCTAssertEqual(store.notice(for: "codex")?.at, start.addingTimeInterval(2 * 3600))
    }

    func testEveryProvidersCardIsTrackedOnItsOwn() {
        let store = ResetNoticeStore(defaults: defaults)
        for card in ["claude", "codex@ab12cd34", "antigravity"] {
            observe(store, after: 0, weekly: 100, card: card)
            observe(store, after: 5 * minute, weekly: 0, card: card)
            XCTAssertNotNil(store.notice(for: card), card)
        }
        XCTAssertNil(store.notice(for: "codex"))
    }

    func testAResetOfALimitTurnedOffShowsNothing() {
        let store = ResetNoticeStore(defaults: defaults)
        observe(store, after: 0, weekly: 100, shown: ["Session"])
        observe(store, after: 5 * minute, weekly: 0, shown: ["Session"])
        XCTAssertNil(store.notice(for: "codex"))
    }

    /// The case this was missing for: Antigravity's weekly pool dropped to 0% days before its reset. The
    /// Other pool, reset at the same moment, is off and stays out of the notice.
    func testAnAntigravityRefreshNotesItsShownPools() async throws {
        let antigravity = AntigravityProvider()
        let notices = ResetNoticeStore(defaults: defaults)
        let shown = antigravity.widgetDescriptors.filter { $0.id != AntigravityMetric.claudeWeeklyID }
        let weekly = [AntigravityMetric.geminiWeeklyID, AntigravityMetric.claudeWeeklyID].map { id in
            antigravity.widgetDescriptors.first { $0.id == id }!.metricLabel
        }
        func snapshot(used: Double, after: TimeInterval) -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: "antigravity", displayName: "Antigravity",
                lines: weekly.map {
                    .progress(label: $0, used: used, limit: 100, format: .percent,
                              resetsAt: start.addingTimeInterval(6 * day), periodDurationMs: Int(7 * day) * 1000)
                },
                refreshedAt: start.addingTimeInterval(after)
            )
        }
        notices.observe(snapshot(used: 30, after: 0), providerID: "antigravity", account: nil, shownLimits: [])
        let data = WidgetDataStore(
            registry: WidgetRegistry(providers: [antigravity.provider], descriptors: antigravity.widgetDescriptors),
            providers: [TestProviderRuntime(
                provider: antigravity.provider, descriptors: antigravity.widgetDescriptors,
                snapshot: snapshot(used: 0, after: 5 * minute)
            )],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() }),
            defaults: defaults, orderedDescriptors: { shown }, resetNotices: notices
        )
        await data.refreshAll()
        XCTAssertEqual(notices.notice(for: "antigravity")?.limits, [weekly[0]])
    }

    func testOnlyTheWinningSnapshotCanReportAnEarlyResetInABatch() async {
        let codex = CodexProvider()
        func reading(used: Double, after: Double) -> ProviderSnapshot {
            ProviderSnapshot(
                providerID: "codex", displayName: "Codex",
                lines: [.progress(label: "Weekly", used: used, limit: 100, format: .percent,
                                  resetsAt: start.addingTimeInterval(3 * day), periodDurationMs: Int(7 * day) * 1000)],
                refreshedAt: start.addingTimeInterval(after)
            )
        }
        for cliWinsWithReset in [false, true] {
            let key = "snapshots-\(cliWinsWithReset)"
            let notices = ResetNoticeStore(defaults: defaults)
            let base: Double = cliWinsWithReset ? 600 : 0
            observe(notices, after: base, weekly: 90, account: nil)
            let app = TestProviderRuntime(
                provider: codex.provider, descriptors: codex.widgetDescriptors,
                snapshot: reading(used: cliWinsWithReset ? 90 : 0, after: base + 300.1)
            )
            let data = WidgetDataStore(
                registry: WidgetRegistry(providers: [codex.provider], descriptors: codex.widgetDescriptors),
                providers: [app], cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: key),
                defaults: defaults, resetNotices: notices
            )
            let winning = reading(used: cliWinsWithReset ? 0 : 90, after: base + 300.9)
            ProviderSnapshotCache(userDefaults: defaults, storageKey: key).store(winning)
            await data.refreshAll(force: true)
            XCTAssertEqual(data.snapshots["codex"]?.lines, winning.lines)
            XCTAssertEqual(notices.notice(for: "codex") != nil, cliWinsWithReset)
            XCTAssertEqual(ResetNoticeStore(defaults: defaults).notice(for: "codex") != nil, cliWinsWithReset)
        }
    }

    func testARefreshFeedsTheStore() async {
        let codex = CodexProvider()
        let notices = ResetNoticeStore(defaults: defaults)
        observe(notices, after: 0, weekly: 100, account: nil)
        let runtime = TestProviderRuntime(
            provider: codex.provider, descriptors: codex.widgetDescriptors,
            snapshot: ProviderSnapshot(
                providerID: "codex", displayName: "Codex",
                lines: [.progress(label: "Weekly", used: 0, limit: 100, format: .percent,
                                  resetsAt: start.addingTimeInterval(3 * day), periodDurationMs: Int(7 * day) * 1000)],
                refreshedAt: start.addingTimeInterval(5 * minute)
            )
        )
        let data = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex.provider], descriptors: codex.widgetDescriptors),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() }),
            defaults: defaults, resetNotices: notices
        )
        await data.refreshAll()
        XCTAssertNotNil(notices.notice(for: "codex"))
    }

    func testPastTimeLabel() {
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 18))!
        let time = { TimeFormatSetting.current.shortTime($0) }
        let today = now.addingTimeInterval(-2 * 3600)
        XCTAssertEqual(Formatters.pastTimeLabel(today, now: now), time(today))
        let earlier = now.addingTimeInterval(-3 * day)
        XCTAssertEqual(Formatters.pastTimeLabel(earlier, now: now), "\(Formatters.weekdayLabel(earlier)) \(time(earlier))")
        let old = now.addingTimeInterval(-7 * day)
        XCTAssertEqual(Formatters.pastTimeLabel(old, now: now), "\(Formatters.monthDayLabel(old)) \(time(old))")
    }

    // MARK: - What counts as seen

    @Observable @MainActor
    final class Screen {
        var popoverShown = false
        var showsDashboard = true
        var seen = 0
    }

    private struct Harness: View {
        let screen: Screen
        /// Height of the content above the label, to push it out of the 200 pt viewport.
        let above: CGFloat

        var body: some View {
            ScrollView(.vertical) {
                if screen.showsDashboard {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: above)
                        ResetNoticeLabel(notice: .init(at: Date(), limits: ["Weekly"])) { _ in screen.seen += 1 }
                    }
                }
            }
            .frame(width: 320, height: 200)
            .environment(\.popoverIsVisible, screen.popoverShown)
        }
    }

    private func mount(_ screen: Screen, above: CGFloat = 0) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Harness(screen: screen, above: above))
        settle(window)
        return window
    }

    private func settle(_ window: NSWindow) {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testClosingThePopoverMarksTheLabelSeenOnlyAfterItWasOpen() {
        let screen = Screen()
        let window = mount(screen)
        XCTAssertEqual(screen.seen, 0, "a closed popover shows nothing")
        screen.popoverShown = true
        settle(window)
        XCTAssertEqual(screen.seen, 0, "still being looked at")
        screen.popoverShown = false
        settle(window)
        XCTAssertEqual(screen.seen, 1)
    }

    func testLeavingTheDashboardMarksTheLabelSeen() {
        let screen = Screen()
        screen.popoverShown = true
        let window = mount(screen)
        screen.showsDashboard = false
        settle(window)
        XCTAssertEqual(screen.seen, 1)
    }

    func testALabelBelowTheVisiblePartIsNotSeen() {
        let screen = Screen()
        screen.popoverShown = true
        let window = mount(screen, above: 600)
        screen.popoverShown = false
        settle(window)
        XCTAssertEqual(screen.seen, 0)
    }
}
