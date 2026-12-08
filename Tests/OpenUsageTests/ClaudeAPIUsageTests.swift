import XCTest
@testable import OpenUsage

/// Fork: the Claude card's API Usage row, read from the Anthropic Admin API's Cost and Messages Usage reports.
final class ClaudeAPIUsageMapperTests: XCTestCase {
    func testCostsAreCentsAndModellessSpendKeepsItsDescription() {
        let costs = ClaudeAPIUsageMapper.costsByModel([
            ["results": [
                ["amount": "123.45", "currency": "USD", "model": "claude-opus-5-5", "description": "Input Tokens"],
                ["amount": "50", "currency": "USD", "model": "claude-opus-5-5", "description": "Output Tokens"],
                ["amount": "10", "currency": "USD", "model": NSNull(), "description": "Code Execution Usage"]
            ]],
            ["results": [
                ["amount": "26.55", "currency": "USD", "model": "claude-haiku-5-5", "description": "Input Tokens"]
            ]]
        ])

        XCTAssertEqual(costs["claude-opus-5-5"] ?? -1, 1.7345, accuracy: 0.000001)
        XCTAssertEqual(costs["claude-haiku-5-5"] ?? -1, 0.2655, accuracy: 0.000001)
        XCTAssertEqual(costs["Code Execution Usage"] ?? -1, 0.10, accuracy: 0.000001)
    }

    func testTokensAddInputCacheAndOutputPerModel() {
        let tokens = ClaudeAPIUsageMapper.tokensByModel([
            ["results": [
                ["model": "claude-opus-5-5", "uncached_input_tokens": 100, "cache_read_input_tokens": 1000,
                 "cache_creation": ["ephemeral_1h_input_tokens": 10, "ephemeral_5m_input_tokens": 20],
                 "output_tokens": 50]
            ]],
            ["results": [["model": "claude-opus-5-5", "uncached_input_tokens": 5, "output_tokens": 5]]]
        ])
        XCTAssertEqual(tokens, ["claude-opus-5-5": 1190])
    }
}

@MainActor
final class ClaudeAPIUsageTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_795_000_000)
    }

    private func usage(
        files: FakeFiles = FakeFiles([ClaudeAPIAuthStore.configPath(cardID: "claude"): #"{"apiKey":"sk-ant-admin01-test"}"#]),
        clock: Clock = Clock(),
        handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) -> (ClaudeAPIUsage, RoutingHTTPClient) {
        let http = RoutingHTTPClient(handler: handler)
        let usage = ClaudeAPIUsage(
            cardID: "claude",
            authStore: ClaudeAPIAuthStore(cardID: "claude", files: files, environment: FakeEnvironment()),
            usageClient: ClaudeAPIUsageClient(http: http),
            periodStartDay: { 1 },
            refreshInterval: { 7_200 },
            now: { clock.now }
        )
        return (usage, http)
    }

    nonisolated private static let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse = { request in
        let page = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "page" }?.value
        if request.url.path.hasSuffix("/cost_report") {
            return page == nil
                ? claudeOK(#"{"data":[{"results":[{"amount":"1000","currency":"USD","model":"claude-opus-5-5"}]}],"has_more":true,"next_page":"p2"}"#)
                : claudeOK(#"{"data":[{"results":[{"amount":"250","currency":"USD","model":"claude-haiku-5-5"}]}],"has_more":false,"next_page":null}"#)
        }
        return claudeOK(#"{"data":[{"results":[{"model":"claude-opus-5-5","uncached_input_tokens":900,"output_tokens":100}]}],"has_more":false}"#)
    }

    func testCombinesCostPagesAndTokens() async throws {
        let (usage, http) = usage(handler: Self.handler)

        let result = await usage.current()

        guard case .values(let label, let values, _, _, _, let breakdown) = try XCTUnwrap(result.line) else {
            return XCTFail("expected a values line")
        }
        XCTAssertNil(result.warning)
        XCTAssertEqual(label, "API Usage")
        XCTAssertEqual(values, [
            MetricValue(number: 12.5, kind: .dollars),
            MetricValue(number: 1000, kind: .count, label: "tokens")
        ])
        XCTAssertEqual(breakdown?.models.map(\.model), ["claude-opus-5-5", "claude-haiku-5-5"])
        XCTAssertTrue(http.requests.allSatisfy {
            $0.headers["x-api-key"] == "sk-ant-admin01-test" && $0.headers["anthropic-version"] != nil
        })
        let costQuery = try XCTUnwrap(http.requests.first?.url.query)
        XCTAssertTrue(costQuery.contains("bucket_width=1d"))
        XCTAssertTrue(costQuery.contains("description"))
        XCTAssertTrue(costQuery.contains("starting_at="))
    }

    func testReusesTheRowUntilTheIntervalPasses() async {
        let clock = Clock()
        let (usage, http) = usage(clock: clock, handler: Self.handler)
        func costCalls() -> Int { http.requests.filter { $0.url.path.hasSuffix("/cost_report") }.count }

        _ = await usage.current()
        XCTAssertEqual(costCalls(), 2)
        clock.now += 7_000
        _ = await usage.current()
        XCTAssertEqual(costCalls(), 2)
        clock.now += 200
        _ = await usage.current()
        XCTAssertEqual(costCalls(), 4)
    }

    func testTokenFailureStillShowsDollars() async throws {
        let (usage, _) = usage { request in
            if request.url.path.hasSuffix("/cost_report") {
                return claudeOK(#"{"data":[{"results":[{"amount":"300","currency":"USD","model":"claude-opus-5-5"}]}],"has_more":false}"#)
            }
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }

        let result = await usage.current()

        guard case .values(_, let values, _, _, _, _) = try XCTUnwrap(result.line) else {
            return XCTFail("expected a values line")
        }
        XCTAssertNil(result.warning)
        XCTAssertEqual(values, [MetricValue(number: 3, kind: .dollars)])
    }

    func testRejectedKeyWarnsAndNoKeyShowsNothing() async {
        let (rejected, _) = usage { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        let rejectedResult = await rejected.current()
        XCTAssertNil(rejectedResult.line)
        XCTAssertEqual(rejectedResult.warning, "API Usage: \(ClaudeAPIAuthError.invalidKey.localizedDescription)")

        let (missing, http) = usage(files: FakeFiles()) { _ in claudeOK("{}") }
        let missingResult = await missing.current()
        XCTAssertEqual(missingResult, ClaudeAPIUsage.Result())
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testEachClaudeCardReadsItsOwnKey() throws {
        let files = FakeFiles()
        let first = ClaudeAPIAuthStore(cardID: "claude@aaaa0001", files: files, environment: FakeEnvironment())
        let second = ClaudeAPIAuthStore(cardID: "claude@bbbb0002", files: files, environment: FakeEnvironment())
        try first.saveAPIKey("sk-ant-admin01-first")
        XCTAssertEqual(first.loadAPIKey()?.apiKey, "sk-ant-admin01-first")
        XCTAssertNil(second.loadAPIKey())
        XCTAssertNotNil(files.files["~/.config/hopusage/anthropic-api/claude@aaaa0001.json"])
    }
}

private func claudeOK(_ json: String) -> HTTPResponse {
    HTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
}
