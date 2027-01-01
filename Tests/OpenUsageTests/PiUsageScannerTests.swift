import XCTest
@testable import OpenUsage

/// The pi log fold-in: parse pi's assistant usage lines, attribute them to the mapped OpenUsage card,
/// and price by pi's carried cost (else the engine). Also covers the shared scan-merge that folds the
/// pi slice into a provider's native scan.
final class PiUsageScannerTests: XCTestCase {
    private func d(_ iso: String) -> Date { OpenUsageISO8601.date(from: iso)! }

    /// Fixture pricing so the carried-$0 fall-through can be exercised: composer priced at $10/M input.
    private let pricing = ModelPricing(
        supplement: PricingSupplement(),
        primary: PricingCatalog(entries: [
            "composer-2.5": ModelRates(
                inputPerMillion: 10, outputPerMillion: 20,
                cacheWritePerMillion: 10, cacheReadPerMillion: 1
            )
        ]),
        secondary: PricingCatalog(entries: [:])
    )

    private let codexPricing = ModelPricing(
        supplement: PricingSupplement(pricing: [
            "gpt-5.6-sol": ModelRates(
                inputPerMillion: 5,
                outputPerMillion: 30,
                cacheWritePerMillion: 6.25,
                cacheReadPerMillion: 0.5
            )
        ]),
        primary: PricingCatalog(entries: [:]),
        secondary: PricingCatalog(entries: [:])
    )

    private func line(
        id: String = "m1", ts: String = "2026-07-12T10:00:00.000Z", provider: String = "anthropic",
        model: String = "claude-opus-4-8", input: Int = 100, output: Int = 50,
        cacheRead: Int = 0, cacheWrite: Int = 0, cacheWrite1h: Int = 0, total: Int = 150,
        cost: String? = "0.5"
    ) -> Data {
        let costJSON = cost.map { ",\"cost\":{\"total\":\($0)}" } ?? ""
        let json = """
        {"type":"message","id":"\(id)","timestamp":"\(ts)","message":{"role":"assistant","provider":"\(provider)","model":"\(model)","usage":{"input":\(input),"output":\(output),"cacheRead":\(cacheRead),"cacheWrite":\(cacheWrite),"cacheWrite1h":\(cacheWrite1h),"totalTokens":\(total)\(costJSON)}}}
        """
        return Data(json.utf8)
    }

    func testOneBatchUsesOneDeduplicatedInputButPricesOnlyItsOwnCard() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("session.jsonl")
        let scanner = PiUsageScanner(
            environment: FakeEnvironment(["PI_CODING_AGENT_SESSION_DIR": directory.path]),
            incrementalScanner: IncrementalJSONLScanner()
        )
        let date = d("2026-07-12T11:00:00Z")
        let claude = line(id: "claude")
        let codex = line(id: "codex", provider: "openai-codex", model: "gpt-5.6-sol", cost: "0")
        let newline = Data("\n".utf8)
        let original = claude + newline + codex + newline + codex + newline
        try original.write(to: url)
        try await ProviderRefreshContext.$batch.withValue(ProviderRefreshBatch()) {
            let a = await scanner.scan(cardID: "claude", now: date, pricing: pricing)
            XCTAssertEqual(a?.series.daily.first?.costUSD, 0.5)
            let extra = line(id: "later", provider: "openai-codex", cost: "9")
            try (original + extra + newline).write(to: url)
            let b = await scanner.scan(cardID: "codex", now: date, pricing: codexPricing)
            XCTAssertEqual(try XCTUnwrap(b?.series.daily.first?.costUSD), 0.002, accuracy: 1e-8)
            XCTAssertEqual(b?.series.daily.first?.totalTokens, 150)
            let otherWindow = await scanner.scan(cardID: "codex", daysBack: 1, now: date, pricing: codexPricing)
            XCTAssertEqual(otherWindow?.series.daily.first?.totalTokens, 300)
        }
        let later = await scanner.scan(cardID: "codex", now: date, pricing: codexPricing)
        XCTAssertEqual(later?.series.daily.first?.totalTokens, 300)
    }

    @MainActor
    func testRefreshAllSharesOnePiReadBetweenClaudeAndCodex() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = directory.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let newline = Data("\n".utf8)
        let first = line(id: "claude")
        let second = line(id: "codex", provider: "openai-codex", model: "gpt-5.6-sol", cost: "0")
        try (first + newline + second + newline + second + newline).write(to: logs.appendingPathComponent("session.jsonl"))
        // Independent, empty caches make a second walk observable even if both cards produce correct totals.
        typealias Scanner = IncrementalJSONLScanner<PiUsageScanner.Entry>
        func cache(_ name: String) -> Scanner {
            Scanner(persistence: .init(namespace: name, schemaVersion: 1, directory: directory,
                                       writeDebounce: .seconds(60)))
        }
        let a = cache("claude")
        let b = cache("codex")
        func pi(_ scanner: Scanner) -> PiUsageScanner {
            PiUsageScanner(environment: FakeEnvironment(["PI_CODING_AGENT_SESSION_DIR": logs.path]),
                           incrementalScanner: scanner)
        }
        let now = d("2026-07-12T11:00:00Z")
        let http = FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)))
        let claude = ClaudeProvider(
            authStore: ClaudeAuthStore(environment: FakeEnvironment(), files: FakeFiles(), keychain: FakeKeychain()),
            usageClient: ClaudeUsageClient(httpClient: http), logUsageScanner: ClaudeLogFixture.scanner(home: nil),
            piUsageScanner: pi(a), now: { now }, pricing: { [pricing] in pricing }
        )
        let codex = CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": "/test/codex"]),
                files: FakeFiles(["/test/codex/auth.json": #"{"tokens":{"access_token":"token"}}"#]),
                keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: http), logUsageScanner: CodexLogFixture.scanner(home: nil),
            piUsageScanner: pi(b), openCodeUsageScanner: OpenCodeCodexUsageScanner(databasePaths: { [] }),
            now: { now }, pricing: { [codexPricing] in codexPricing }, fallbackModel: { nil }
        )
        let defaults = makeScratchDefaults("SharedPi")
        let cards: [ProviderRuntime] = [claude, codex]
        let store = WidgetDataStore(registry: .from(cards), providers: cards,
                                    cache: ProviderSnapshotCache(userDefaults: defaults), defaults: defaults)
        await store.refreshAll(force: true)
        let root = logs.resolvingSymlinksInPath().path
        let firstReads = await a.pendingUpsertCountForTesting(identity: root)
        let secondReads = await b.pendingUpsertCountForTesting(identity: root)
        await a.flushPendingWrites()
        await b.flushPendingWrites()
        XCTAssertEqual(firstReads + secondReads, 1)
        XCTAssertEqual(store.localSnapshots["claude"]?.usageHistory?.series.daily.first?.costUSD, 0.5)
        let usage = try XCTUnwrap(store.localSnapshots["codex"]?.usageHistory?.series.daily.first)
        XCTAssertEqual(usage.totalTokens, 150)
        XCTAssertEqual(try XCTUnwrap(usage.costUSD), 0.002, accuracy: 1e-8)
    }

    // MARK: - Parsing

    func testParsesMappedAnthropicLine() {
        let entry = PiUsageScanner.parseLine(line())
        XCTAssertEqual(entry?.cardID, "claude")
        XCTAssertEqual(entry?.model, "claude-opus-4-8")
        XCTAssertEqual(entry?.carriedCost, 0.5)
        XCTAssertEqual(entry?.reportedTotalTokens, 150)
        XCTAssertEqual(entry?.tokens.input, 100)
        XCTAssertEqual(entry?.tokens.output, 50)
    }

    func testSplitsCacheWriteBucketsBy1hPortion() {
        let entry = PiUsageScanner.parseLine(line(cacheWrite: 1000, cacheWrite1h: 400))
        XCTAssertEqual(entry?.tokens.cacheWrite1h, 400)
        XCTAssertEqual(entry?.tokens.cacheWrite5m, 600)
    }

    func testMapsCodexAndSkipsUnmappedAndNonAssistant() {
        XCTAssertEqual(PiUsageScanner.parseLine(line(provider: "openai-codex"))?.cardID, "codex")
        XCTAssertNil(PiUsageScanner.parseLine(line(provider: "nvidia-nim")))
        let userLine = Data(#"{"type":"message","timestamp":"2026-07-12T10:00:00.000Z","message":{"role":"user","provider":"anthropic","usage":{}}}"#.utf8)
        XCTAssertNil(PiUsageScanner.parseLine(userLine))
    }

    // MARK: - Aggregation

    func testCarriedCostUsedWhenPresent() {
        let scan = PiUsageScanner.aggregate(
            entries: [PiUsageScanner.parseLine(line(cost: "0.5"))!],
            cardID: "claude", since: .distantPast, pricing: .empty
        )
        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(scan.series.daily.first?.totalTokens, 150)
    }

    func testZeroCarriedCostFallsThroughToPricing() {
        // Cursor logs $0; the engine prices composer's 100 input @ $10/M + 50 output @ $20/M = $0.002.
        let entry = PiUsageScanner.parseLine(line(provider: "cursor", model: "composer-2.5", cost: "0"))!
        let scan = PiUsageScanner.aggregate(entries: [entry], cardID: "cursor", since: .distantPast, pricing: pricing)
        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.002, accuracy: 0.00001)
    }

    func testZeroCostCodexFallbackUsesCodexLongContextRates() throws {
        let pricing = codexPricing
        let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
            provider: "openai-codex", model: "gpt-5.6-sol",
            input: 200_000, output: 10_000, cacheRead: 100_000, total: 310_000, cost: "0"
        )))
        let scan = PiUsageScanner.aggregate(
            entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing
        )

        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 1.98, accuracy: 0.000_001)
    }

    func testPositiveCarriedCodexCostWinsOverSharedEstimator() throws {
        let pricing = codexPricing
        let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
            ts: "2026-10-06T00:00:00.000Z",
            provider: "openai-codex", model: "gpt-5.6-sol",
            input: 200_000, output: 10_000, cacheRead: 100_000, total: 310_000, cost: "0.25"
        )))
        let scan = PiUsageScanner.aggregate(
            entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing
        )

        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.25, accuracy: 0.000_001)
    }

    func testCodexEstimatorReceivesLoggedRequestTimestamp() throws {
        let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
            ts: "2026-10-05T23:59:59.999Z", provider: "openai-codex",
            model: "codex-auto-review", input: 60_000, output: 10_000,
            cacheRead: 40_000, total: 110_000, cost: "0"
        )))
        let pricing = TestPricing.bundled
        let scan = PiUsageScanner.aggregate(
            entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing
        )

        XCTAssertEqual(scan.modelUsage?.daily.first?.models.first?.model, "codex-auto-review")
        XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), 0.0248, accuracy: 0.000_001)
    }

    func testCodexAutoReviewEstimatesRespectEffectiveBoundary() throws {
        let pricing = TestPricing.bundled
        let cases: [(timestamp: String, cost: Double)] = [
            ("2026-10-05T23:59:59.999Z", 0.0248),
            ("2026-10-06T00:00:00.000Z", 0),
            ("2026-10-06T00:00:00.001Z", 0)
        ]
        for carriedCost in [nil, "0"] as [String?] {
            for test in cases {
                // Pi records disjoint input and cache buckets, unlike native Codex's inclusive input.
                let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
                    ts: test.timestamp, provider: "openai-codex", model: "codex-auto-review",
                    input: 60_000, output: 10_000, cacheRead: 40_000, total: 110_000, cost: carriedCost
                )))
                let scan = PiUsageScanner.aggregate(
                    entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing
                )

                XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), test.cost, accuracy: 0.000_001)
                XCTAssertEqual(scan.series.daily.first?.totalTokens, 110_000)
                let model = try XCTUnwrap(scan.modelUsage?.daily.first?.models.first)
                XCTAssertEqual(scan.modelUsage?.daily.first?.models.count, 1)
                XCTAssertEqual(model.model, "codex-auto-review")
                XCTAssertEqual(model.totalTokens, 110_000)
                XCTAssertEqual(try XCTUnwrap(model.costUSD), test.cost, accuracy: 0.000_001)
                XCTAssertTrue(scan.unknownModelsByDay.isEmpty)
            }
        }
    }

    func testCodexAutoReviewPositiveCarriedCostChangesOnlyAtEffectiveBoundary() throws {
        let pricing = TestPricing.bundled
        let cases: [(timestamp: String, cost: Double)] = [
            ("2026-10-05T23:59:59.999Z", 0.75),
            ("2026-10-06T00:00:00.000Z", 0),
            ("2026-10-06T00:00:00.001Z", 0)
        ]
        for test in cases {
            let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
                ts: test.timestamp, provider: "openai-codex", model: "codex-auto-review",
                input: 60_000, output: 10_000, cacheRead: 40_000, total: 110_000, cost: "0.75"
            )))
            let scan = PiUsageScanner.aggregate(
                entries: [entry], cardID: "codex", since: .distantPast, pricing: pricing
            )

            XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), test.cost, accuracy: 0.000_001)
            XCTAssertEqual(scan.series.daily.first?.totalTokens, 110_000)
            XCTAssertEqual(scan.modelUsage?.daily.first?.models.first?.model, "codex-auto-review")
            XCTAssertTrue(scan.unknownModelsByDay.isEmpty)
        }
    }

    func testAutoReviewCarriedCostOnAnotherProviderRemainsUnchanged() throws {
        let entry = try XCTUnwrap(PiUsageScanner.parseLine(line(
            ts: "2026-10-06T00:00:00.000Z", provider: "anthropic", model: "codex-auto-review", cost: "0.75"
        )))
        let scan = PiUsageScanner.aggregate(
            entries: [entry], cardID: "claude", since: .distantPast, pricing: .empty
        )

        XCTAssertEqual(try XCTUnwrap(scan.series.daily.first?.costUSD), 0.75, accuracy: 0.000_001)
    }

    func testUnpriceableZeroCostBecomesUnknownModel() {
        let entry = PiUsageScanner.parseLine(line(provider: "cursor", model: "mystery-model", cost: "0"))!
        let scan = PiUsageScanner.aggregate(entries: [entry], cardID: "cursor", since: .distantPast, pricing: .empty)
        XCTAssertTrue(scan.series.daily.isEmpty)
        XCTAssertEqual(scan.unknownModelsByDay["2026-07-12"], ["mystery-model"])
    }

    func testDedupDropsRepeatedIDs() {
        let entries = [PiUsageScanner.parseLine(line(id: "dup"))!, PiUsageScanner.parseLine(line(id: "dup"))!]
        let scan = PiUsageScanner.aggregate(entries: PiUsageScanner.dedup(entries), cardID: "claude", since: .distantPast, pricing: .empty)
        XCTAssertEqual(scan.series.daily.first?.costUSD ?? 0, 0.5, accuracy: 0.0001)
    }

    func testFiltersToRequestedCard() {
        let scan = PiUsageScanner.aggregate(
            entries: [PiUsageScanner.parseLine(line(provider: "openai-codex"))!],
            cardID: "claude", since: .distantPast, pricing: .empty
        )
        XCTAssertTrue(scan.series.daily.isEmpty)
    }

    // MARK: - Mapping and merge

    func testProviderMapping() {
        XCTAssertEqual(PiProviderMapping.cardID(forPiProvider: "claude-agent-sdk"), "claude")
        XCTAssertEqual(PiProviderMapping.cardID(forPiProvider: "zhipu"), "zai")
        XCTAssertNil(PiProviderMapping.cardID(forPiProvider: "nvidia-nim"))
    }

    func testMergedSumsNativeAndPiOnSameDay() {
        let native = DailyUsageAccumulator.merged([
            PiUsageScanner.aggregate(entries: [PiUsageScanner.parseLine(line(id: "n", cost: "1.0"))!], cardID: "claude", since: .distantPast, pricing: .empty)
        ])
        let pi = PiUsageScanner.aggregate(entries: [PiUsageScanner.parseLine(line(id: "p", cost: "0.5"))!], cardID: "claude", since: .distantPast, pricing: .empty)
        let merged = DailyUsageAccumulator.merged([native, pi])
        XCTAssertEqual(merged?.series.daily.first?.costUSD ?? 0, 1.5, accuracy: 0.0001)
        XCTAssertEqual(merged?.series.daily.first?.totalTokens, 300)
    }

    func testMergedReturnsNilWhenAllNil() {
        XCTAssertNil(DailyUsageAccumulator.merged([nil, nil]))
    }
}
