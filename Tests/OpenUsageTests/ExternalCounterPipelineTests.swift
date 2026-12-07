import Foundation
import XCTest
@testable import OpenUsage

/// Re-review of item 17: counters that are each in range can still overflow once added — the fields
/// of one request (`promptTokens`, `totalTokens`) or the days of a period. Follow a pi log line all
/// the way to the spend rows and their model breakdown; nothing on the way may trap.
final class ExternalCounterPipelineTests: XCTestCase {
    private let half = Int.max / 2 + 1 // 2^62: valid on its own, overflows when two are added
    private let now = OpenUsageISO8601.date(from: "2026-07-12T12:00:00.000Z")!

    private func piLine(at timestamp: String, id: String, input: Int, cacheRead: Int, total: Int) -> Data {
        Data("""
        {"type":"message","id":"\(id)","timestamp":"\(timestamp)","message":{"role":"assistant","provider":"anthropic","model":"claude-opus-4-8","usage":{"input":\(input),"output":1,"cacheRead":\(cacheRead),"cacheWrite":0,"totalTokens":\(total)}}}
        """.utf8)
    }

    private func spendRows(_ lines: [Data]) throws -> [MetricLine] {
        let entries = try lines.map { try XCTUnwrap(PiUsageScanner.parseLine($0)) }
        let scan = PiUsageScanner.aggregate(entries: entries, cardID: "claude", since: .distantPast, pricing: TestPricing.bundled)
        var rows: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            scan.series, to: &rows, now: now, unknownModelsByDay: scan.unknownModelsByDay,
            modelUsage: scan.modelUsage, modelSourceNote: "Estimated from local logs."
        )
        return rows
    }

    private func tokens(_ row: MetricLine?) -> Double? {
        guard case .values(_, let values, _, _, _, _)? = row else { return nil }
        return values.first { $0.kind == .count }?.number
    }

    private func row(_ label: String, in rows: [MetricLine]) -> MetricLine? {
        rows.first { if case .values(let l, _, _, _, _, _) = $0 { l == label } else { false } }
    }

    /// One request whose input and cache-read fields are each valid but sum past `Int.max`.
    func testFieldsOfOneRequestThatOverflowTogetherDoNotTrap() throws {
        let rows = try spendRows([
            piLine(at: "2026-07-12T10:00:00.000Z", id: "a", input: half, cacheRead: half, total: 10)
        ])

        XCTAssertEqual(tokens(row("Today", in: rows)), 10)
        XCTAssertEqual(tokens(row("Last 30 Days", in: rows)), 10)
        XCTAssertEqual(TokenBreakdown(input: half, cacheRead: half).promptTokens, Int.max)
        XCTAssertEqual(TokenBreakdown(input: half, cacheRead: half, output: half).totalTokens, Int.max)
    }

    /// Two days, each in range, whose sum over the period overflows; the model breakdown sums the same
    /// model across both days.
    func testDaysThatOverflowTogetherSaturateThePeriodAndItsModelBreakdown() throws {
        let rows = try spendRows([
            piLine(at: "2026-07-11T10:00:00.000Z", id: "a", input: 1, cacheRead: 0, total: half),
            piLine(at: "2026-07-12T10:00:00.000Z", id: "b", input: 1, cacheRead: 0, total: half),
        ])

        let period = try XCTUnwrap(row("Last 30 Days", in: rows))
        XCTAssertEqual(tokens(period), Double(Int.max))
        guard case .values(_, _, _, _, _, let breakdown) = period else { return XCTFail("not a values row") }
        XCTAssertEqual(breakdown?.models.first?.totalTokens, Int.max)
    }
}
