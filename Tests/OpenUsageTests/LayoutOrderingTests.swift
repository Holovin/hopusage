import XCTest
@testable import OpenUsage

/// Fork: a metric added in an update joins a saved order where it's declared, not at the end.
final class LayoutOrderingTests: XCTestCase {
    func testNewMetricsLandAfterTheirDeclaredNeighbor() {
        let saved = ["oc.session", "oc.weekly", "oc.monthly", "oc.trend", "oc.today"]
        let valid = ["oc.session", "oc.weekly", "oc.monthly", "oc.zenBalance", "oc.apiUsage", "oc.trend", "oc.today"]

        XCTAssertEqual(LayoutOrdering.normalizedMetricIDs(saved, validIDs: valid), valid)
    }

    func testKeepsTheUsersOrderDropsUnknownIDsAndFollowsTheDeclaredNeighbor() {
        let saved = ["b", "gone", "a"]
        XCTAssertEqual(LayoutOrdering.normalizedMetricIDs(saved, validIDs: ["new", "a", "b", "c"]),
                       ["new", "b", "c", "a"])
    }
}
