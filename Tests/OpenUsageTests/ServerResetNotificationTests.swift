import XCTest
@testable import OpenUsage

/// Fork: the Server Resets alert — any unexpected change before the scheduled reset: usage going down,
/// or the reset time moving while the window is in use.
final class ServerResetNotificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 3600
    private let week: TimeInterval = 7 * 24 * 3600
    private let toggles = PaceNotificationToggles(
        underTenPercent: false, healthyToClose: false, closeToRunningOut: false, serverReset: true
    )

    /// A primed state that last saw `used` with the scheduled reset `resetIn` from now.
    private func seen(used: Double, resetIn: TimeInterval) -> NotificationState {
        NotificationState(
            resetsAt: now.addingTimeInterval(resetIn),
            previousBucket: .healthy,
            primed: true,
            previousUsedFraction: used
        )
    }

    /// One observation: `used` now, with the reset `newResetIn` from now (`nil` = no reset reported).
    private func step(
        from previous: NotificationState,
        used: Double,
        newResetIn: TimeInterval?
    ) -> PaceNotificationLogic.Transition {
        PaceNotificationLogic.transitions(
            state: .level(.normal),
            fraction: 1 - used,
            resetsAt: newResetIn.map { now.addingTimeInterval($0) },
            previous: previous,
            toggles: toggles,
            now: now
        )
    }

    func testAnEarlyResetWithAFreshWindowFires() {
        XCTAssertEqual(step(from: seen(used: 0.18, resetIn: 3 * 24 * hour), used: 0, newResetIn: week).fire, [.serverReset])
    }

    /// Regression: a plan upgrade cleared a nearly spent weekly limit but kept its reset time, and a
    /// session had already used a little of the fresh limit by the next refresh. No alert came.
    func testAPlanUpgradeThatKeepsTheResetTimeFires() {
        let previous = seen(used: 1.0, resetIn: 28 * hour)
        XCTAssertEqual(step(from: previous, used: 0.01, newResetIn: 28 * hour).fire, [.serverReset])
    }

    func testADropWhenTheProviderStopsReportingTheResetFires() {
        XCTAssertEqual(step(from: seen(used: 0.6, resetIn: 2 * hour), used: 0, newResetIn: nil).fire, [.serverReset])
    }

    func testAResetTimeMovingInARunningWindowFires() {
        let previous = seen(used: 0.4, resetIn: 3 * hour)
        XCTAssertEqual(step(from: previous, used: 0.4, newResetIn: 5 * hour).fire, [.serverReset])
        XCTAssertEqual(step(from: previous, used: 0.4, newResetIn: 1 * hour).fire, [.serverReset])
    }

    func testRoundingAndJitterDoNotFire() {
        let previous = seen(used: 0.4, resetIn: 3 * hour)
        // Usage stepping back one point.
        XCTAssertTrue(step(from: previous, used: 0.39, newResetIn: 3 * hour).fire.isEmpty)
        // Reset time moving by under 5 minutes.
        XCTAssertTrue(step(from: previous, used: 0.4, newResetIn: 3 * hour + 4 * 60).fire.isEmpty)
        // Normal growth.
        XCTAssertTrue(step(from: previous, used: 0.5, newResetIn: 3 * hour).fire.isEmpty)
    }

    func testAnUnstartedWindowWhoseResetFollowsTheClockDoesNotFire() {
        // Some providers report an unused window's reset as "now + window" and move it on every refresh.
        XCTAssertTrue(step(from: seen(used: 0, resetIn: 5 * hour - 300), used: 0, newResetIn: 5 * hour).fire.isEmpty)
    }

    func testTheScheduledResetDoesNotFire() {
        // Within 5 minutes of the expected reset: the normal rollover.
        XCTAssertTrue(step(from: seen(used: 0.9, resetIn: 4 * 60), used: 0, newResetIn: week).fire.isEmpty)
        // Already past the expected reset.
        XCTAssertTrue(step(from: seen(used: 0.9, resetIn: -60), used: 0, newResetIn: week).fire.isEmpty)
    }

    func testTheToggleGatesTheAlert() {
        let result = PaceNotificationLogic.transitions(
            state: .level(.normal), fraction: 1, resetsAt: now.addingTimeInterval(week),
            previous: seen(used: 0.4, resetIn: 3 * 24 * hour),
            toggles: PaceNotificationToggles(underTenPercent: true, healthyToClose: true, closeToRunningOut: true),
            now: now
        )
        XCTAssertTrue(result.fire.isEmpty)
    }

    func testAUsageDropClearsTheWindowsFiredAlerts() {
        var previous = seen(used: 0.95, resetIn: 3 * 24 * hour)
        previous.firedMilestones = [.underTenPercent]
        previous.wasUnderTenPercent = true
        let result = step(from: previous, used: 0, newResetIn: 3 * 24 * hour)
        XCTAssertFalse(result.newState.firedMilestones.contains(.underTenPercent))
        XCTAssertFalse(result.newState.wasUnderTenPercent)
        XCTAssertEqual(result.newState.previousUsedFraction, 0)
    }

    func testAnAlertFiresOnceForOneChange() {
        let first = step(from: seen(used: 0.8, resetIn: 2 * hour), used: 0, newResetIn: 5 * hour)
        XCTAssertEqual(first.fire, [.serverReset])
        XCTAssertTrue(step(from: first.newState, used: 0, newResetIn: 5 * hour).fire.isEmpty)
    }

    @MainActor
    func testAnotherAccountStartsAFreshBaselineInsteadOfAlerting() async {
        let evaluator = QuotaNotificationEvaluator()
        var posted: [String] = []
        func pass(used: Double, account: String) async {
            var data = WidgetData(title: "Weekly", icon: .providerMark("claude"), kind: .percent, used: used, limit: 100)
            data.resetsAt = now.addingTimeInterval(3 * 24 * hour)
            data.periodDurationMs = Int(week * 1000)
            await evaluator.evaluate(
                metrics: [.init(key: "claude.weekly", providerID: "claude", data: data, account: account)],
                toggles: toggles, now: now, providerName: { $0 },
                post: { id, _, _, _ in posted.append(id); return true }
            )
        }
        await pass(used: 80, account: "a")
        await pass(used: 5, account: "b")
        XCTAssertTrue(posted.isEmpty)
        await pass(used: 0, account: "b")
        XCTAssertEqual(posted, ["claude.serverReset"])
    }

    func testTheSettingsRowReadsServerResets() {
        XCTAssertEqual(PaceMilestone.serverReset.settingLabel, "Server Resets")
    }
}
