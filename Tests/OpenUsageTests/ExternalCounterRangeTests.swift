import XCTest
@testable import OpenUsage

/// Token counters come from files and APIs the app doesn't control. A value that is negative, too
/// large for `Int`, or that overflows a running total must cost that one record, never the process.
final class ExternalCounterRangeTests: XCTestCase {
    private func piLine(input: String, output: String = "50", total: String = "150") -> Data {
        Data("""
        {"type":"message","id":"m","timestamp":"2026-07-12T10:00:00.000Z","message":{"role":"assistant","provider":"anthropic","model":"claude-opus-4-8","usage":{"input":\(input),"output":\(output),"cacheRead":0,"cacheWrite":0,"totalTokens":\(total)}}}
        """.utf8)
    }

    func testPiKeepsOrdinaryCountersAndRejectsInvalidOnes() {
        XCTAssertEqual(PiUsageScanner.parseLine(piLine(input: "100"))?.tokens.input, 100)
        XCTAssertNil(PiUsageScanner.parseLine(piLine(input: "-5")), "a negative counter is not usage")
        XCTAssertNil(PiUsageScanner.parseLine(piLine(input: "1e300")), "unrepresentable as Int")
        XCTAssertNil(PiUsageScanner.parseLine(piLine(input: "1", total: "9.3e18")), "just past Int.max")
    }

    func testPiTotalsSaturateInsteadOfOverflowing() {
        let date = OpenUsageISO8601.date(from: "2026-07-12T10:00:00.000Z")!
        let huge = PiUsageScanner.Entry(
            id: nil, timestamp: date, cardID: "claude", model: "m", carriedCost: 1,
            tokens: TokenBreakdown(input: 1), reportedTotalTokens: Int.max / 2 + 1
        )
        let scan = PiUsageScanner.aggregate(entries: [huge, huge, huge], cardID: "claude", since: .distantPast, pricing: TestPricing.bundled)
        XCTAssertEqual(scan.series.daily.first?.totalTokens, Int.max)
        XCTAssertEqual(scan.modelUsage?.daily.first?.models.first?.totalTokens, Int.max)
    }
}
