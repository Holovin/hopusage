import XCTest
@testable import OpenUsage

/// Locks OpenCode's default metric placement (owner-confirmed). Fork: every row above the fold, in the
/// Claude/Codex order — Go caps, Today, Yesterday, Usage Trend, Last 30 Days, then the off-by-default
/// Zen Balance and API Usage — and nothing pinned.
@MainActor
final class OpenCodeLayoutTests: XCTestCase {
    private let enabled = ["opencode.session", "opencode.weekly", "opencode.monthly",
                           "opencode.today", "opencode.yesterday", "opencode.trend", "opencode.last30"]
    private let optIn = ["opencode.zenBalance", "opencode.apiUsage"]

    func testDeclaredOrderMatchesClaudeAndCodex() {
        XCTAssertEqual(OpenCodeProvider().widgetDescriptors.map(\.id), enabled + optIn)
    }

    func testGoAndSpendRowsAreOnAndTheConsoleRowsOff() {
        for id in enabled {
            XCTAssertTrue(DefaultLayout.metricIDs.contains(id), "\(id) should be enabled by default")
        }
        for id in optIn {
            XCTAssertFalse(DefaultLayout.metricIDs.contains(id), "\(id) should be off by default")
        }
    }

    func testEveryRowStaysAboveTheFold() {
        for id in enabled + optIn {
            XCTAssertFalse(DefaultLayout.expandedMetricIDs.contains(id), "\(id) should stay above the fold")
        }
    }

    func testNothingPinnedByDefault() {
        XCTAssertFalse(
            DefaultLayout.pinnedMetricIDs.contains { $0.hasPrefix("opencode.") },
            "a freshly auto-enabled provider adds no menu-bar pins (matches Grok/Devin)"
        )
    }
}
