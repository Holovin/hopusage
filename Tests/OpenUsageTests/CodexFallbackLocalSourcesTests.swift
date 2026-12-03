import XCTest
@testable import OpenUsage

/// The Fallback Model choice is a Codex-card setting, not a rollout-scanner one: an unknown model must
/// be estimated the same way whichever local source (native rollouts, pi, OpenCode) logged it, while
/// a recorded cost, a known rate, and free auto-review keep priority.
@MainActor
final class CodexFallbackLocalSourcesTests: XCTestCase {
    private let reference = "gpt-5.6-sol"
    private let now = OpenUsageISO8601.date(from: "2099-02-20T16:00:00.000Z")!
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent("sessions/s"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tempDir) }

    private func pricing() -> ModelPricing {
        ModelPricing(
            supplement: PricingSupplement(
                pricing: [reference: ModelRates(inputPerMillion: 5, outputPerMillion: 30, cacheWritePerMillion: 5, cacheReadPerMillion: 0.5)],
                fallbackModels: ["codex": [reference]]
            ),
            primary: PricingCatalog(entries: [:]),
            secondary: PricingCatalog()
        )
    }

    private func piLine(id: String, model: String, cost: String) -> String {
        """
        {"type":"message","id":"\(id)","timestamp":"2099-02-20T14:00:00.000Z","message":{"role":"assistant","provider":"openai-codex","model":"\(model)","usage":{"input":100,"output":50,"cacheRead":0,"cacheWrite":0,"totalTokens":150,"cost":{"total":\(cost)}}}}
        """
    }

    private func provider(fallback: String?) throws -> CodexProvider {
        let pi = [piLine(id: "p1", model: "unlisted-pi", cost: "0"), piLine(id: "p2", model: "carried-pi", cost: "0.7")]
        try pi.joined(separator: "\n").appending("\n")
            .write(to: tempDir.appendingPathComponent("sessions/s/session.jsonl"), atomically: true, encoding: .utf8)
        // The scanner skips files untouched since the window opened.
        try FileManager.default.setAttributes(
            [.modificationDate: now], ofItemAtPath: tempDir.appendingPathComponent("sessions/s/session.jsonl").path
        )
        let ms = Int(OpenUsageISO8601.date(from: "2099-02-20T14:00:00.000Z")!.timeIntervalSince1970 * 1000)
        let openCode = OpenCodeCodexUsageScanner(
            authStore: openCodeAuthStore(files: FakeFiles(["/oc/auth.json": #"{"openai":{"type":"oauth","access":"token"}}"#])),
            sqlite: OpenCodeFakeSQLite(data: ["/oc/opencode.db": "[[\(ms),0,150,\"unlisted-oc\",100,0,0,50,0,\"oc1\"]]"]),
            databasePaths: { ["/oc/opencode.db"] }
        )
        let pricing = pricing()
        return CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": "/tmp/codex-home"]),
                files: FakeFiles(["/tmp/codex-home/auth.json": #"{"tokens":{"access_token":"token"}}"#]),
                keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)))),
            logUsageScanner: CodexLogFixture.scanner(home: nil),
            piUsageScanner: PiUsageScanner(
                environment: FakeEnvironment(["PI_CODING_AGENT_SESSION_DIR": tempDir.appendingPathComponent("sessions").path]),
                homeDirectory: { FileManager.default.temporaryDirectory },
                incrementalScanner: IncrementalJSONLScanner<PiUsageScanner.Entry>()
            ),
            openCodeUsageScanner: openCode,
            now: { [now] in now },
            pricing: { pricing },
            fallbackModel: { fallback }
        )
    }

    private func models(_ snapshot: ProviderSnapshot) throws -> [String: ModelUsageEntry] {
        let day = try XCTUnwrap(snapshot.usageHistory?.modelUsage?.daily.first { $0.date == "2099-02-20" })
        return Dictionary(uniqueKeysWithValues: day.models.map { ($0.model, $0) })
    }

    func testUnknownPiAndOpenCodeModelsUseTheSelectedFallback() async throws {
        let snapshot = await try provider(fallback: reference).refresh()
        let models = try models(snapshot)

        // 100 input × $5/M + 50 output × $30/M.
        XCTAssertEqual(models["unlisted-pi"]?.costUSD ?? -1, 0.002, accuracy: 1e-9)
        XCTAssertEqual(models["unlisted-oc"]?.costUSD ?? -1, 0.002, accuracy: 1e-9)
        XCTAssertEqual(models["carried-pi"]?.costUSD ?? -1, 0.7, accuracy: 1e-9, "a recorded cost still wins")
        let history = try XCTUnwrap(snapshot.usageHistory)
        XCTAssertEqual(history.fallbackPricingModelsByDay?["2099-02-20"], [reference])
        XCTAssertEqual(history.unknownModelsByDay["2099-02-20"], ["unlisted-pi", "unlisted-oc"], "the warning stays")
    }

    func testNoneKeepsUnknownPiAndOpenCodeModelsOutOfTheTotals() async throws {
        let snapshot = await try provider(fallback: nil).refresh()
        let models = try models(snapshot)

        XCTAssertNil(models["unlisted-pi"])
        XCTAssertNil(models["unlisted-oc"])
        XCTAssertEqual(snapshot.usageHistory?.unknownModelsByDay["2099-02-20"], ["unlisted-pi", "unlisted-oc"])
        XCTAssertNil(snapshot.usageHistory?.fallbackPricingModelsByDay)
    }

    func testFreeAutoReviewStaysFreeWithAFallbackSelected() {
        let entry = PiUsageScanner.Entry(
            id: "r1", timestamp: now, cardID: "codex", model: CodexUsagePricing.autoReviewModel, carriedCost: 0,
            tokens: TokenBreakdown(input: 100, output: 50), reportedTotalTokens: 150
        )
        let scan = PiUsageScanner.aggregate(
            entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing(),
            fallback: (reference, { _, _, _ in 1 })
        )
        XCTAssertEqual(scan.series.daily.first?.costUSD, 0)
        XCTAssertNil(scan.fallbackPricingModelsByDay)
    }
}
