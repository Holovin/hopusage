import os
import XCTest
@testable import OpenUsage

@MainActor
final class ClaudeHistoryTransferTests: XCTestCase {
    private let session = "11111111-1111-4111-8111-111111111111"

    private func terminalHome() throws -> URL {
        let home = try ClaudeLogFixture.makeUserHome(claudeFiles: [
            "workspace/\(session).jsonl": ClaudeLogFixture.usageLine(
                timestamp: OpenUsageISO8601.string(from: Date()), input: 100, output: 10, costUSD: 1
            )
        ])
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try #"{"oauthAccount":{"accountUuid":"user-a","organizationUuid":"personal"}}"#
            .write(to: home.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        return home
    }

    private func scanner(_ home: URL, organization: String) -> ClaudeLogUsageScanner {
        ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]), homeDirectory: { home }, incrementalScanner: IncrementalJSONLScanner(),
            accountUUID: "user-a", organizationUUID: organization
        )
    }

    func testSessionNewlyIndexedByDesktopStopsCountingForTheTerminalLogin() async throws {
        let home = try terminalHome()
        let personal = scanner(home, organization: "personal")
        let initial = await personal.scan(now: Date(), pricing: TestPricing.bundled)
        XCTAssertEqual(initial?.series.daily.first?.totalTokens, 110)
        let index = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/user-a/team")
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true)
        try #"{"cliSessionId":"\#(session)"}"#
            .write(to: index.appendingPathComponent("local_1.json"), atomically: true, encoding: .utf8)

        let after = await personal.scan(now: Date(), pricing: TestPricing.bundled)
        let team = await scanner(home, organization: "team").scan(now: Date(), pricing: TestPricing.bundled)
        XCTAssertEqual(after?.series.daily, [], "A missing result would retain 110 tokens on the personal card")
        XCTAssertEqual(team?.series.daily.first?.totalTokens, 110)
    }

    func testTerminalLoginSwitchDuringTheScanDropsTheInFlightHistory() async throws {
        let home = try terminalHome()
        let before = await scanner(home, organization: "personal").scopedScan(now: Date(), pricing: TestPricing.bundled)
        let oldContext = try XCTUnwrap(before.context)
        XCTAssertEqual(before.history?.series.daily.first?.totalTokens, 110)
        // The scan starts under the personal login. The check before publication sees the team's.
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let switching = ClaudeLogUsageScanner(
            environment: FakeEnvironment([:]), homeDirectory: { home }, incrementalScanner: IncrementalJSONLScanner(),
            accountUUID: "user-a", organizationUUID: "personal",
            currentDefaultLoginIdentity: {
                reads.withLock { $0 += 1; return $0 == 1 ? "user-a|personal" : "user-a|team" }
            }
        )
        let provider = ClaudeProvider(
            logUsageScanner: switching, allowsUnattributedPiUsage: false, pricing: { TestPricing.bundled }
        )
        let snapshot = await provider.snapshotWithLocalUsage(mapped: ClaudeMappedUsage(plan: nil, lines: []), warning: nil)
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertNil(snapshot.usageHistory)
        XCTAssertEqual(snapshot.historyContext?.canReuse(oldContext), false)
        XCTAssertNil(snapshot.line(label: "Today"))
    }
}
