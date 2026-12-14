import XCTest
@testable import OpenUsage

/// Fork: the OpenCode card's Zen Balance and API Usage rows, read from the OpenCode Console API.
final class OpenCodeConsoleMapperTests: XCTestCase {
    func testBalancePrefersAvailableMicroCents() throws {
        let line = try OpenCodeConsoleMapper.balanceLine(Data(#"""
        {"balanceMicroCents":"600000000","availableMicroCents":"499873328","creditLimitMicroCents":null}
        """#.utf8))
        guard case .values(let label, let values, _, _, _, _) = line else { return XCTFail("expected a values line") }
        XCTAssertEqual(label, "Zen Balance")
        XCTAssertEqual(values.first?.number ?? -1, 4.99873328, accuracy: 0.000001)
        XCTAssertEqual(values.first?.kind, .dollars)
    }

    func testIdentityReadsWorkspaceAndScopes() throws {
        let identity = try OpenCodeConsoleMapper.identity(Data(#"""
        {"workspace":{"id":"wrk_1","name":"Default"},"scopes":["usage:read"]}
        """#.utf8))
        XCTAssertEqual(identity, .init(workspaceID: "wrk_1", scopes: ["usage:read"]))
        XCTAssertThrowsError(try OpenCodeConsoleMapper.identity(Data("{}".utf8)))
    }

    func testExportSumsThePeriodPerModel() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        let csv = """
        day,user_type,user_id,user_name,provider,model,requests,input_tokens,output_tokens,cache_read_tokens,cache_write_5m_tokens,cache_write_1h_tokens,cost_micro_cents,cost_usd\r
        2026-10-31,user,u1,Old,anthropic,claude-opus,1,999,0,0,0,0,900000000,9.00\r
        2026-11-01,user,u1,"Doe, Jane",anthropic,claude-opus,2,100,10,1000,0,0,126672,0.00126672\r
        2026-11-02,user,u1,Jane,openai,gpt-6.3-astra,1,50,5,0,5,0,200000000,2.00\r
        2026-11-03,user,u1,Jane,anthropic,claude-opus,1,10,0,0,0,0,100000000,1.00\r

        """
        let models = try OpenCodeConsoleMapper.models(csv: Data(csv.utf8), periodStart: start, calendar: calendar)

        XCTAssertEqual(models.map(\.model), ["gpt-6.3-astra", "claude-opus"])
        XCTAssertEqual(models[0].costUSD, 2, accuracy: 0.000001)
        XCTAssertEqual(models[0].tokens, 60)
        XCTAssertEqual(models[1].costUSD, 1.00126672, accuracy: 0.000001)
        XCTAssertEqual(models[1].tokens, 1120)
    }

    func testCSVKeepsQuotedCommasAndQuotes() {
        XCTAssertEqual(OpenCodeConsoleMapper.parseCSV("a,\"b, \"\"c\"\"\",d\nx,y,z\n"),
                       [["a", "b, \"c\"", "d"], ["x", "y", "z"]])
    }
}

@MainActor
final class OpenCodeConsoleUsageTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_795_000_000)
    }

    nonisolated private static let csv = """
    day,model,input_tokens,output_tokens,cost_micro_cents
    2099-01-01,claude-opus,100,20,350000000

    """

    nonisolated private static func handler(scopes: String = #"["billing:read","usage:read"]"#)
        -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { request in
            switch request.url.path {
            case "/console/api/v2/me":
                return ok(#"{"workspace":{"id":"wrk_1"},"scopes":\#(scopes)}"#)
            case "/console/api/billing/status":
                return ok(#"{"balanceMicroCents":"500000000","availableMicroCents":"500000000"}"#)
            case "/console/api/v2/usage/export":
                return ok(csv)
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
    }

    private func usage(
        files: FakeFiles = FakeFiles([OpenCodeConsoleAuthStore.configPath(cardID: "opencode"): #"{"apiKey":"oc_sk_test"}"#]),
        clock: Clock = Clock(),
        handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) -> (OpenCodeConsoleUsage, RoutingHTTPClient) {
        let http = RoutingHTTPClient(handler: handler)
        let usage = OpenCodeConsoleUsage(
            cardID: "opencode",
            authStore: OpenCodeConsoleAuthStore(cardID: "opencode", files: files, environment: FakeEnvironment()),
            client: OpenCodeConsoleClient(http: http),
            periodStartDay: { 1 },
            refreshInterval: { 7_200 },
            now: { clock.now }
        )
        return (usage, http)
    }

    func testShowsBalanceAndUsageWithTheWorkspaceHeader() async throws {
        let (usage, http) = usage(handler: Self.handler())

        let result = await usage.current()

        XCTAssertNil(result.warning)
        XCTAssertEqual(result.lines.map(\.label), ["Zen Balance", "API Usage"])
        guard case .values(_, let values, _, _, _, let breakdown) = result.lines[1] else {
            return XCTFail("expected a values line")
        }
        XCTAssertEqual(values, [MetricValue(number: 3.5, kind: .dollars), MetricValue(number: 120, kind: .count, label: "tokens")])
        XCTAssertEqual(breakdown?.models.map(\.model), ["claude-opus"])
        XCTAssertTrue(http.requests.allSatisfy { $0.headers["Authorization"] == "Bearer oc_sk_test" })
        let billing = try XCTUnwrap(http.requests.first { $0.url.path.hasSuffix("/billing/status") })
        XCTAssertEqual(billing.headers["x-org-id"], "wrk_1")
        let export = try XCTUnwrap(http.requests.first { $0.url.path.hasSuffix("/usage/export") })
        XCTAssertEqual(export.url.query, "range=90d")
    }

    func testBalanceRefreshesEveryTimeButTheExportWaitsForTheInterval() async {
        let clock = Clock()
        let (usage, http) = usage(clock: clock, handler: Self.handler())
        func calls(_ suffix: String) -> Int { http.requests.filter { $0.url.path.hasSuffix(suffix) }.count }

        _ = await usage.current()
        clock.now += 7_000
        _ = await usage.current()
        XCTAssertEqual(calls("/billing/status"), 2)
        XCTAssertEqual(calls("/usage/export"), 1)
        XCTAssertEqual(calls("/v2/me"), 1)
        clock.now += 200
        _ = await usage.current()
        XCTAssertEqual(calls("/usage/export"), 2)
    }

    func testMissingScopeWarnsAndSkipsThatRow() async {
        let (usage, http) = usage(handler: Self.handler(scopes: #"["usage:read"]"#))

        let result = await usage.current()

        XCTAssertEqual(result.lines.map(\.label), ["API Usage"])
        XCTAssertEqual(result.warning,
                       "Zen Balance: \(OpenCodeConsoleError.missingScope("billing:read").localizedDescription)")
        XCTAssertFalse(http.requests.contains { $0.url.path.hasSuffix("/billing/status") })
    }

    func testRejectedKeyWarnsAndNoKeyShowsNothing() async {
        let (rejected, _) = usage { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        let rejectedResult = await rejected.current()
        XCTAssertTrue(rejectedResult.lines.isEmpty)
        XCTAssertEqual(rejectedResult.warning, "OpenCode API: \(OpenCodeConsoleAuthError.invalidKey.localizedDescription)")

        let (missing, http) = usage(files: FakeFiles()) { _ in ok("{}") }
        let missingResult = await missing.current()
        XCTAssertEqual(missingResult, OpenCodeConsoleUsage.Result())
        XCTAssertTrue(http.requests.isEmpty)
    }
}

private func ok(_ body: String) -> HTTPResponse {
    HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
}
