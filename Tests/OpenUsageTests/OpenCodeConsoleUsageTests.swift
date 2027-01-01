import XCTest
import os
@testable import OpenUsage

/// Fork: the OpenCode card's API Balance row, read from the OpenCode Console API.
final class OpenCodeConsoleMapperTests: XCTestCase {
    func testBalancePrefersAvailableMicroCents() throws {
        let balance = try OpenCodeConsoleMapper.balance(Data(#"""
        {"balanceMicroCents":"600000000","availableMicroCents":"499873328","creditLimitMicroCents":null}
        """#.utf8))
        XCTAssertEqual(balance, 4.99873328, accuracy: 0.000001)
    }

    func testLineShowsWhicheverHalfAnswered() {
        let models = [BilledUsageItem(name: "m", costUSD: 0.04, tokens: 10)]
        func values(_ line: MetricLine?) -> [MetricValue]? {
            guard case .values(_, let values, _, _, _, _)? = line else { return nil }
            return values
        }
        XCTAssertEqual(values(OpenCodeConsoleMapper.line(models: models, balance: nil)),
                       [MetricValue(number: 0.04, kind: .dollars)])
        XCTAssertEqual(values(OpenCodeConsoleMapper.line(models: nil, balance: 5)),
                       [MetricValue(number: 5, kind: .dollars, label: "left")])
        XCTAssertNil(OpenCodeConsoleMapper.line(models: nil, balance: nil))
    }

    func testIdentityReadsWorkspaceAndScopes() throws {
        let identity = try OpenCodeConsoleMapper.identity(Data(#"""
        {"workspace":{"id":"wrk_1","name":"Default"},"scopes":["usage:read"]}
        """#.utf8))
        XCTAssertEqual(identity, .init(workspaceID: "wrk_1", scopes: ["usage:read"]))
        XCTAssertThrowsError(try OpenCodeConsoleMapper.identity(Data("{}".utf8)))
    }

    func testExportSumsEveryRowPerModel() throws {
        let csv = """
        day,user_type,user_id,user_name,provider,model,requests,input_tokens,output_tokens,cache_read_tokens,cache_write_5m_tokens,cache_write_1h_tokens,cost_micro_cents,cost_usd\r
        2026-11-01,user,u1,"Doe, Jane",anthropic,claude-opus,2,100,10,1000,0,0,126672,0.00126672\r
        2026-11-02,user,u1,Jane,openai,gpt-6.3-astra,1,50,5,0,5,0,200000000,2.00\r
        2026-11-03,user,u1,Jane,anthropic,claude-opus,1,10,0,0,0,0,100000000,1.00\r

        """
        let models = try OpenCodeConsoleMapper.models(csv: Data(csv.utf8))

        XCTAssertEqual(models.map(\.name), ["gpt-6.3-astra", "claude-opus"])
        XCTAssertEqual(models[0].costUSD, 2, accuracy: 0.000001)
        XCTAssertEqual(models[0].tokens, 60)
        XCTAssertEqual(models[1].costUSD, 1.00126672, accuracy: 0.000001)
        XCTAssertEqual(models[1].tokens, 1120)
    }

    func testCSVKeepsQuotedCommasQuotesAndEmbeddedLineBreaks() throws {
        var rows: [[String]] = []
        try OpenCodeConsoleMapper.forEachRow(in: Data("a,\"b, \"\"c\"\"\",d\r\nx,\"雨\r\n☃️\",z".utf8)) { rows.append($0) }
        XCTAssertEqual(rows, [["a", "b, \"c\"", "d"], ["x", "雨\r\n☃️", "z"]])
    }

    func testExportSkipsMalformedRowsAndAcceptsAHeaderWithoutData() throws {
        let header = "model,cost_usd,input_tokens\n"
        XCTAssertEqual(try OpenCodeConsoleMapper.models(csv: Data(header.utf8)), [])
        XCTAssertThrowsError(try OpenCodeConsoleMapper.models(csv: Data()))
        XCTAssertThrowsError(try OpenCodeConsoleMapper.models(csv: Data(header.utf8) + Data([0xFF])))
        let data = Data((header + "bad,1\n\n" + String(repeating: "m,0.5,2\n", count: 10_000)).utf8)
        XCTAssertEqual(try OpenCodeConsoleMapper.models(csv: data), [.init(name: "m", costUSD: 5000, tokens: 20000)])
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
            refreshInterval: { 7_200 },
            now: { clock.now }
        )
        return (usage, http)
    }

    func testShowsBalanceAndUsageWithTheWorkspaceHeader() async throws {
        let (usage, http) = usage(handler: Self.handler())

        let result = await usage.current()

        XCTAssertNil(result.warning)
        XCTAssertEqual(result.lines.map(\.label), ["API Balance"])
        guard case .values(_, let values, _, _, _, let breakdown) = result.lines[0] else {
            return XCTFail("expected a values line")
        }
        XCTAssertEqual(values, [MetricValue(number: 3.5, kind: .dollars), MetricValue(number: 5, kind: .dollars, label: "left")])
        XCTAssertEqual(breakdown?.models.map(\.model), ["claude-opus"])
        XCTAssertTrue(http.requests.allSatisfy { $0.headers["Authorization"] == "Bearer oc_sk_test" })
        let billing = try XCTUnwrap(http.requests.first { $0.url.path.hasSuffix("/billing/status") })
        XCTAssertEqual(billing.headers["x-org-id"], "wrk_1")
        let export = try XCTUnwrap(http.requests.first { $0.url.path.hasSuffix("/usage/export") })
        XCTAssertEqual(export.url.query, "range=30d")
    }

    func testAnExportThatReturnsAfterAKeyChangeCannotReplaceTheNewerUsage() async {
        let path = OpenCodeConsoleAuthStore.configPath(cardID: "opencode")
        let files = FakeFiles([path: #"{"apiKey":"oc_sk_before"}"#])
        let entered = expectation(description: "Old export is in flight")
        let gate = ConcurrentRequestProbe(expected: 2)
        let (usage, http) = usage(files: files) { request in
            if request.url.path.hasSuffix("/usage/export"),
               request.headers["Authorization"] == "Bearer oc_sk_before" {
                entered.fulfill()
                await gate.enter()
                return ok("model,cost_usd,input_tokens\nobsolete,123,1\n")
            }
            return try await Self.handler()(request)
        }
        let previous = Task { await usage.current() }
        await fulfillment(of: [entered], timeout: 2)
        usage.invalidate()
        files.files[path] = #"{"apiKey":"oc_sk_after"}"#
        let current = await usage.current()
        await gate.enter()
        let obsolete = await previous.value
        XCTAssertTrue(obsolete.lines.isEmpty)
        XCTAssertFalse(current.lines.isEmpty)
        let next = await usage.current()
        XCTAssertEqual(current, next)
        XCTAssertEqual(http.requests.filter { $0.url.path.hasSuffix("/usage/export") }.count, 2)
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

    func testTheBreakdownNamesItsSourceAndKeepsTokensTheRowDoesNotShow() async {
        let (usage, _) = usage(handler: Self.handler())

        let result = await usage.current()

        guard case .values(_, let values, _, _, _, let breakdown)? = result.lines.first else { return XCTFail("expected a values line") }
        XCTAssertFalse(values.contains { $0.label == "tokens" })
        XCTAssertEqual(breakdown?.totalTokens, 120)
        XCTAssertEqual(breakdown?.sourceNote, "From the OpenCode usage export, last 30 days")
    }

    func testAnExportWithOnlyAHeaderShowsZeroSpendWithoutABreakdown() async {
        let (usage, _) = usage { request in
            request.url.path.hasSuffix("/usage/export")
                ? ok("day,model,input_tokens,output_tokens,cost_micro_cents\n")
                : try await Self.handler()(request)
        }

        let result = await usage.current()

        XCTAssertNil(result.warning)
        guard case .values(_, let values, _, _, _, let breakdown)? = result.lines.first else { return XCTFail("expected a values line") }
        XCTAssertEqual(values, [MetricValue(number: 0, kind: .dollars), MetricValue(number: 5, kind: .dollars, label: "left")])
        XCTAssertNil(breakdown)
    }

    func testUnterminatedQuotedFieldKeepsThePreviousExportAndRetries() async throws {
        let clock = Clock()
        let exports = OSAllocatedUnfairLock(initialState: 0)
        let (usage, _) = usage(clock: clock) { request in
            if request.url.path.hasSuffix("/usage/export"),
               exports.withLock({ $0 += 1; return $0 }) == 2 {
                return ok("model,cost_usd\nok,1\n\"unfinished,2\nlost,3\n")
            }
            return try await Self.handler()(request)
        }
        let good = await usage.current()
        clock.now += 7_200
        let failed = await usage.current()
        XCTAssertNotNil(failed.warning)
        XCTAssertEqual(failed.lines, good.lines)
        clock.now += OpenCodeConsoleUsage.retryDelay
        let recovered = await usage.current()
        XCTAssertEqual(exports.withLock { $0 }, 3)
        XCTAssertEqual(recovered, good)

        let quoted = Data("model,cost_usd\nx,\"1.5\"".utf8)
        XCTAssertEqual(try OpenCodeConsoleMapper.models(csv: quoted).first?.costUSD, 1.5)
        XCTAssertThrowsError(try OpenCodeConsoleMapper.models(csv: Data("model,cost_usd\nx,\"1\"\"".utf8)))
    }

    func testAFailedExportKeepsTheLastSpendWarnsAndIsRetriedInFifteenMinutes() async {
        let clock = Clock()
        let failing = OSAllocatedUnfairLock(initialState: false)
        let (usage, http) = usage(clock: clock) { request in
            if request.url.path.hasSuffix("/usage/export"), failing.withLock({ $0 }) {
                return HTTPResponse(statusCode: 500, headers: [:], body: Data())
            }
            return try await Self.handler()(request)
        }
        func exportCalls() -> Int { http.requests.filter { $0.url.path.hasSuffix("/usage/export") }.count }
        let good = await usage.current()
        XCTAssertFalse(good.lines.isEmpty)
        failing.withLock { $0 = true }

        clock.now += 7_200
        let failed = await usage.current()
        XCTAssertEqual(failed.lines, good.lines)
        XCTAssertEqual(failed.warning, "API usage: OpenCode request failed (HTTP 500).")
        XCTAssertEqual(exportCalls(), 2)

        clock.now += 14 * 60
        _ = await usage.current()
        XCTAssertEqual(exportCalls(), 2)

        clock.now += 60
        _ = await usage.current()
        XCTAssertEqual(exportCalls(), 3)
    }

    func testMissingScopeWarnsAndShowsOnlyTheSpend() async {
        let (usage, http) = usage(handler: Self.handler(scopes: #"["usage:read"]"#))

        let result = await usage.current()

        guard case .values(_, let values, _, _, _, _)? = result.lines.first else { return XCTFail("expected a values line") }
        XCTAssertEqual(values, [MetricValue(number: 3.5, kind: .dollars)])
        XCTAssertEqual(result.warning,
                       "Zen balance: \(OpenCodeConsoleError.missingScope("billing:read").localizedDescription)")
        XCTAssertFalse(http.requests.contains { $0.url.path.hasSuffix("/billing/status") })
    }

    func testMissingScopeAsksForTheScopesAgainNextTime() async {
        let granted = OSAllocatedUnfairLock(initialState: false)
        let (usage, http) = usage { request in
            if request.url.path.hasSuffix("/v2/me") {
                let scopes = granted.withLock { $0 } ? #"["billing:read","usage:read"]"# : #"["usage:read"]"#
                return try await Self.handler(scopes: scopes)(request)
            }
            return try await Self.handler()(request)
        }

        _ = await usage.current()
        granted.withLock { $0 = true }
        let result = await usage.current()

        XCTAssertEqual(http.requests.filter { $0.url.path.hasSuffix("/v2/me") }.count, 2)
        XCTAssertNil(result.warning)
        guard case .values(_, let values, _, _, _, _)? = result.lines.first else { return XCTFail("expected a values line") }
        XCTAssertEqual(values.last, MetricValue(number: 5, kind: .dollars, label: "left"))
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
