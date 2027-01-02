import XCTest
@testable import OpenUsage

@MainActor
final class BilledUsageTests: XCTestCase {
    func testItemsRankByCostThenTokensThenNameAndDropEmptyOnes() {
        let items = BilledUsage.items(
            costs: ["zeta": 2, "alpha": 2, "empty": 0, "omega": 2, "": 0.25],
            tokens: ["zeta": 10, "alpha": 10, "empty": 0, "omega": 20]
        )
        XCTAssertEqual(items.map(\.name), ["omega", "alpha", "zeta", ModelUsageEntry.unattributedModelName])
    }

    func testANegativeCostStaysInTheListWhileTheTotalStopsAtZero() {
        let row = BilledUsage.row(BilledUsage.items(costs: ["a": 1, "b": -3], tokens: [:]), sourceNote: "note")
        XCTAssertEqual(row.values, [MetricValue(number: 0, kind: .dollars)])
        XCTAssertEqual(row.breakdown?.totalCostUSD, 0)
        XCTAssertEqual(row.breakdown?.models, [
            ModelUsageEntry(model: "a", totalTokens: 0, costUSD: 1),
            ModelUsageEntry(model: "b", totalTokens: 0, costUSD: -3)
        ])
    }

    func testTheTailFoldsIntoOtherAndListsEveryFoldedItem() throws {
        let items = (1...7).map { BilledUsageItem(name: "M\($0)", costUSD: Double(10 - $0), tokens: $0 * 100) }
        let row = BilledUsage.row(items, sourceNote: "note")
        XCTAssertEqual(row.values, [MetricValue(number: 42, kind: .dollars)])
        let breakdown = try XCTUnwrap(row.breakdown)
        XCTAssertEqual(breakdown.totalTokens, 2800)
        XCTAssertEqual(breakdown.totalCostUSD, 42)
        XCTAssertEqual(breakdown.sourceNote, "note")
        XCTAssertEqual(breakdown.models.map(\.model), ["M1", "M2", "M3", "M4", "M5", ModelUsageEntry.otherModelName])
        XCTAssertEqual(breakdown.models.last, ModelUsageEntry(
            model: ModelUsageEntry.otherModelName, totalTokens: 1300, costUSD: 7,
            variants: [
                ModelUsageVariant(model: "M6", totalTokens: 600, costUSD: 4),
                ModelUsageVariant(model: "M7", totalTokens: 700, costUSD: 3)
            ]
        ))
    }

    func testEachCardReadsItsOwnKeyAndIgnoresTheEnvironment() throws {
        let files = FakeFiles()
        let environment = FakeEnvironment(["OPENCODE_API_KEY": "env"])
        let first = OpenCodeConsoleAuthStore(cardID: "a", files: files, environment: environment)
        let second = OpenCodeConsoleAuthStore(cardID: "b", files: files, environment: environment)
        XCTAssertNil(first.currentAPIKey())
        try first.saveAPIKey("saved")
        XCTAssertEqual(first.currentAPIKey(), "saved")
        XCTAssertNil(second.currentAPIKey())
    }

    func testRefreshIntervalDefaultsToTwoHoursAndResetClearsOnlyIt() {
        let defaults = makeScratchDefaults()
        XCTAssertEqual(APIProviderRefreshSetting.current(cardID: "opencode", defaults: defaults).interval, 2 * 60 * 60)
        defaults.set("4h", forKey: APIProviderRefreshSetting.key(cardID: "opencode"))
        defaults.set("keep", forKey: "openusage.other")
        APIProviderRefreshSetting.removeAll(from: defaults)
        XCTAssertNil(defaults.object(forKey: APIProviderRefreshSetting.key(cardID: "opencode")))
        XCTAssertEqual(defaults.string(forKey: "openusage.other"), "keep")
    }
}
