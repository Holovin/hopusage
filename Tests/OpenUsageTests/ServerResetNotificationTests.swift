import XCTest
@testable import OpenUsage

/// Fork: the Server Resets alert — usage dropping to 0% well before the scheduled reset, with a fresh
/// full-length window starting now.
final class ServerResetNotificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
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

    private func step(
        from previous: NotificationState,
        used: Double = 0,
        newResetIn: TimeInterval? = nil,
        period: TimeInterval? = nil
    ) -> PaceNotificationLogic.Transition {
        PaceNotificationLogic.transitions(
            state: .level(.normal),
            fraction: 1 - used,
            resetsAt: now.addingTimeInterval(newResetIn ?? week),
            period: period ?? week,
            previous: previous,
            toggles: toggles,
            now: now
        )
    }

    func testAnEarlyDropToZeroWithAFreshWindowFires() {
        let result = step(from: seen(used: 0.18, resetIn: 3 * 24 * 3600))
        XCTAssertEqual(result.fire, [.serverReset])
    }

    func testAFreshWindowRoundedByTheProviderStillCounts() {
        let result = step(from: seen(used: 0.18, resetIn: 3 * 24 * 3600), newResetIn: week - 40 * 60)
        XCTAssertEqual(result.fire, [.serverReset])
    }

    func testTheScheduledResetDoesNotFire() {
        // Within 5 minutes of the expected reset: the normal rollover, not an anomaly.
        XCTAssertTrue(step(from: seen(used: 0.9, resetIn: 4 * 60)).fire.isEmpty)
        // Already past the expected reset.
        XCTAssertTrue(step(from: seen(used: 0.9, resetIn: -60)).fire.isEmpty)
    }

    func testANewResetThatIsNotAFullWindowAwayDoesNotFire() {
        XCTAssertTrue(step(from: seen(used: 0.5, resetIn: 3 * 24 * 3600), newResetIn: 2 * 24 * 3600).fire.isEmpty)
    }

    func testUsageThatIsNotZeroOrWasAlreadyZeroDoesNotFire() {
        XCTAssertTrue(step(from: seen(used: 0.5, resetIn: 3 * 24 * 3600), used: 0.02).fire.isEmpty)
        XCTAssertTrue(step(from: seen(used: 0, resetIn: 3 * 24 * 3600)).fire.isEmpty)
    }

    func testTheToggleGatesTheAlert() {
        let result = PaceNotificationLogic.transitions(
            state: .level(.normal), fraction: 1, resetsAt: now.addingTimeInterval(week), period: week,
            previous: seen(used: 0.4, resetIn: 3 * 24 * 3600),
            toggles: PaceNotificationToggles(underTenPercent: true, healthyToClose: true, closeToRunningOut: true),
            now: now
        )
        XCTAssertTrue(result.fire.isEmpty)
    }

    func testAnEarlyResetClearsTheWindowsFiredAlerts() {
        var previous = seen(used: 0.95, resetIn: 3 * 24 * 3600)
        previous.firedMilestones = [.underTenPercent]
        previous.wasUnderTenPercent = true
        let result = step(from: previous)
        XCTAssertFalse(result.newState.firedMilestones.contains(.underTenPercent))
        XCTAssertFalse(result.newState.wasUnderTenPercent)
        XCTAssertEqual(result.newState.previousUsedFraction, 0)
    }

    func testTheSettingsRowReadsServerResets() {
        XCTAssertEqual(PaceMilestone.serverReset.settingLabel, "Server Resets")
    }
}
