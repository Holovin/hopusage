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

    private func bucket(_ input: Any, _ output: Any, project: String = "p") -> [String: Any] {
        ["results": [["project_id": project, "input_tokens": input, "output_tokens": output]]]
    }

    func testOpenAITokensSkipInvalidResultsAndSaturateTheSum() {
        XCTAssertEqual(OpenAIAPIUsageMapper.tokensByProject([bucket(100, 50)])["p"], 150)
        // A negative counter must not silently cancel a real one (-100 + 150 = 50).
        XCTAssertEqual(OpenAIAPIUsageMapper.tokensByProject([bucket(-100, 150), bucket(10, 0)])["p"], 10)
        XCTAssertEqual(OpenAIAPIUsageMapper.tokensByProject([bucket(1e300, 1), bucket(10, 0)])["p"], 10)
        let big = Double(Int.max / 4)
        XCTAssertEqual(OpenAIAPIUsageMapper.tokensByProject([bucket(big, big), bucket(big, big), bucket(big, big)])["p"], Int.max)
    }
}
