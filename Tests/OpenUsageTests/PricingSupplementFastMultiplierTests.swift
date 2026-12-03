import XCTest
@testable import OpenUsage

/// A dated slug can match several fast-multiplier bases (`gpt-5` and `gpt-5.5` both prefix
/// `gpt-5.5-2026-04-23`). The most specific base must win every time, whatever order the rules
/// were declared in or the dictionary happens to iterate.
final class PricingSupplementFastMultiplierTests: XCTestCase {
    private func json(_ rules: [(String, Double)]) -> Data {
        let body = rules.map { "\"\($0.0)\": \($0.1)" }.joined(separator: ", ")
        return Data("{\"pricing\": {}, \"alias_rules\": [], \"fast_multipliers\": {\(body)}}".utf8)
    }

    func testTheMostSpecificBaseWinsInEitherDeclarationOrder() throws {
        for rules in [[("gpt-5", 2.0), ("gpt-5.5", 2.5)], [("gpt-5.5", 2.5), ("gpt-5", 2.0)]] {
            // Every dictionary instance has its own iteration order; try many to catch a lucky one.
            for _ in 0..<50 {
                let supplement = try PricingSupplement.decode(from: json(rules))
                XCTAssertEqual(supplement.fastMultiplier(for: "gpt-5.5-2026-04-23"), 2.5)
                XCTAssertEqual(supplement.fastMultiplier(for: "openai/gpt-5.5-2026-04-23"), 2.5)
            }
        }
    }

    func testTheGeneralBaseStillCoversItsOwnDatedSlugs() throws {
        let supplement = try PricingSupplement.decode(from: json([("gpt-5", 2.0), ("gpt-5.5", 2.5)]))
        XCTAssertEqual(supplement.fastMultiplier(for: "gpt-5-2025-08-07"), 2.0)
        XCTAssertNil(supplement.fastMultiplier(for: "claude-opus-4-8"))
    }
}
