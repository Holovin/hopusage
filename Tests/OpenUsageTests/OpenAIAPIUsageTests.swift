import XCTest
@testable import OpenUsage

final class OpenAIAPIPeriodTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testStartsOnTheChosenDayOfThisOrThePreviousMonth() {
        let cases: [(name: String, day: Int, now: Date, expected: Date)] = [
            ("1st", 1, date(2026, 11, 18), date(2026, 11, 1, hour: 0)),
            ("day already passed", 5, date(2026, 11, 18), date(2026, 11, 5, hour: 0)),
            ("day is today", 18, date(2026, 11, 18), date(2026, 11, 18, hour: 0)),
            ("day still ahead", 20, date(2026, 11, 18), date(2026, 10, 20, hour: 0)),
            ("31st in a 30-day month", 31, date(2026, 11, 30), date(2026, 11, 30, hour: 0)),
            ("31st ahead, previous month has it", 31, date(2026, 11, 18), date(2026, 10, 31, hour: 0)),
            ("30th ahead, previous month is February", 30, date(2026, 3, 10), date(2026, 2, 28, hour: 0)),
            ("previous month crosses a year", 15, date(2027, 1, 3), date(2026, 12, 15, hour: 0))
        ]

        for entry in cases {
            XCTAssertEqual(OpenAIAPIPeriod.start(day: entry.day, now: entry.now, calendar: calendar), entry.expected, entry.name)
        }
    }
}

final class OpenAIAPIUsageMapperTests: XCTestCase {
    func testAggregatesCostsAndTokensPerProjectAndRanksByCost() {
        let costs = OpenAIAPIUsageMapper.costsByProject([
            ["results": [
                ["project_id": "proj_a", "amount": ["value": 1.5, "currency": "usd"]],
                ["project_id": "proj_b", "amount": ["value": 4.0, "currency": "usd"]]
            ]],
            ["results": [
                ["project_id": "proj_a", "amount": ["value": 0.5, "currency": "usd"]],
                ["project_id": NSNull(), "amount": ["value": 0.25, "currency": "usd"]]
            ]]
        ])
        let tokens = OpenAIAPIUsageMapper.tokensByProject([
            ["results": [
                ["project_id": "proj_a", "input_tokens": 1000, "output_tokens": 200],
                ["project_id": "proj_b", "input_tokens": 50, "output_tokens": 50]
            ]]
        ])

        XCTAssertEqual(costs, ["proj_a": 2.0, "proj_b": 4.0, "": 0.25])
        XCTAssertEqual(tokens, ["proj_a": 1200, "proj_b": 100])

        let projects = OpenAIAPIUsageMapper.projects(costs: costs, tokens: tokens, names: ["proj_b": "Backend"])
        XCTAssertEqual(projects.map(\.name), ["Backend", "proj_a", ModelUsageEntry.unattributedModelName])
        XCTAssertEqual(projects.map(\.costUSD), [4.0, 2.0, 0.25])
    }

    func testUsageLineCarriesTotalsAndFoldsTheTailIntoOther() throws {
        let projects = (1...7).map {
            BilledUsageItem(name: "P\($0)", costUSD: Double(10 - $0), tokens: $0 * 100)
        }
        let line = OpenAIAPIUsageMapper.usageLine(projects: projects, includesTokens: true, periodStart: Date())

        guard case .values(let label, let values, _, _, _, let breakdown) = line else {
            return XCTFail("expected a values line")
        }
        XCTAssertEqual(label, "API Usage")
        XCTAssertEqual(values, [
            MetricValue(number: 42, kind: .dollars),
            MetricValue(number: 2800, kind: .count, label: "tokens")
        ])
        let models = try XCTUnwrap(breakdown?.models)
        XCTAssertEqual(models.map(\.model), ["P1", "P2", "P3", "P4", "P5", ModelUsageEntry.otherModelName])
        XCTAssertEqual(models.last?.costUSD, 7)
        XCTAssertEqual(models.last?.totalTokens, 1300)
        XCTAssertEqual(breakdown?.totalCostUSD, 42)
    }

    func testEqualProjectsAreOrderedByTheirDisplayedNameAndEmptyOnesAreDropped() {
        let projects = OpenAIAPIUsageMapper.projects(
            costs: ["proj_1": 2, "proj_2": 2, "proj_3": 0, "proj_4": 2],
            tokens: ["proj_1": 10, "proj_2": 10, "proj_3": 0, "proj_4": 20],
            names: ["proj_1": "Zeta", "proj_2": "Alpha", "proj_4": "Omega"]
        )
        XCTAssertEqual(projects.map(\.name), ["Omega", "Alpha", "Zeta"])
    }

    func testANegativeCostStaysInTheListWhileTheTotalStopsAtZero() {
        let projects = OpenAIAPIUsageMapper.projects(costs: ["proj_a": 1, "proj_b": -3], tokens: [:], names: [:])
        let line = OpenAIAPIUsageMapper.usageLine(projects: projects, includesTokens: false, periodStart: Date())

        guard case .values(_, let values, _, _, _, let breakdown) = line else { return XCTFail("expected a values line") }
        XCTAssertEqual(values, [MetricValue(number: 0, kind: .dollars)])
        XCTAssertEqual(breakdown?.totalCostUSD, 0)
        XCTAssertEqual(breakdown?.models, [
            ModelUsageEntry(model: "proj_a", totalTokens: 0, costUSD: 1),
            ModelUsageEntry(model: "proj_b", totalTokens: 0, costUSD: -3)
        ])
    }

    func testOtherListsEveryFoldedProjectAndTheNoteNamesTheSource() {
        let start = Date(timeIntervalSince1970: 1_795_000_000)
        let costs = Dictionary(uniqueKeysWithValues: (1...7).map { ("proj_\($0)", Double(10 - $0)) })
        let projects = OpenAIAPIUsageMapper.projects(costs: costs, tokens: ["proj_6": 60, "proj_7": 70], names: ["proj_7": "Last"])
        let line = OpenAIAPIUsageMapper.usageLine(projects: projects, includesTokens: true, periodStart: start)

        guard case .values(_, _, _, _, _, let breakdown) = line else { return XCTFail("expected a values line") }
        XCTAssertEqual(breakdown?.models.last, ModelUsageEntry(
            model: ModelUsageEntry.otherModelName, totalTokens: 130, costUSD: 7,
            variants: [
                ModelUsageVariant(model: "proj_6", totalTokens: 60, costUSD: 4),
                ModelUsageVariant(model: "Last", totalTokens: 70, costUSD: 3)
            ]
        ))
        XCTAssertEqual(breakdown?.sourceNote, "From the OpenAI Costs API since \(OpenAIAPIUsageMapper.periodLabel(start))")
    }

    func testUsageLineWithoutTokensShowsDollarsOnly() {
        let line = OpenAIAPIUsageMapper.usageLine(
            projects: [BilledUsageItem(name: "A", costUSD: 3, tokens: 0)],
            includesTokens: false, periodStart: Date()
        )
        guard case .values(_, let values, _, _, _, _) = line else { return XCTFail("expected a values line") }
        XCTAssertEqual(values, [MetricValue(number: 3, kind: .dollars)])
    }

    func testPagesReadTheCursorOnlyWhileMoreRemain() {
        let more = BilledUsagePages.bucketPage(Data(#"{"data":[{"results":[]}],"has_more":true,"next_page":"p2"}"#.utf8))
        let last = BilledUsagePages.bucketPage(Data(#"{"data":[],"has_more":false,"next_page":"p3"}"#.utf8))
        XCTAssertEqual(more?.nextPage, "p2")
        XCTAssertEqual(more?.buckets.count, 1)
        XCTAssertNil(last?.nextPage)
        XCTAssertNil(BilledUsagePages.bucketPage(Data(#"{"error":{}}"#.utf8)))

        let projects = OpenAIAPIUsageMapper.projectsPage(Data(#"{"data":[{"id":"proj_a","name":"App"},{"id":"proj_b","name":" "}],"has_more":true,"last_id":"proj_b"}"#.utf8))
        XCTAssertEqual(projects?.names, ["proj_a": "App", "proj_b": "proj_b"])
        XCTAssertEqual(projects?.lastID, "proj_b")
    }
}

@MainActor
final class OpenAIAPIUsageTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_795_000_000)
    }

    private func usage(
        files: FakeFiles = FakeFiles([OpenAIAPIAuthStore.configPath(cardID: "codex@ab12cd34"): #"{"apiKey":"sk-admin-test"}"#]),
        clock: Clock = Clock(),
        handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) -> (OpenAIAPIUsage, RoutingHTTPClient) {
        let http = RoutingHTTPClient(handler: handler)
        let usage = OpenAIAPIUsage(
            cardID: "codex@ab12cd34",
            authStore: OpenAIAPIAuthStore(cardID: "codex@ab12cd34", files: files, environment: FakeEnvironment()),
            usageClient: OpenAIAPIUsageClient(http: http),
            periodStartDay: { 1 },
            refreshInterval: { 7_200 },
            now: { clock.now }
        )
        return (usage, http)
    }

    nonisolated private static let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse = { request in
        let path = request.url.path
        let page = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "page" }?.value
        if path.hasSuffix("/costs") {
            return page == nil
                ? okResponse(#"{"data":[{"results":[{"project_id":"proj_a","amount":{"value":10}}]}],"has_more":true,"next_page":"c2"}"#)
                : okResponse(#"{"data":[{"results":[{"project_id":"proj_b","amount":{"value":2.5}}]}],"has_more":false}"#)
        }
        if path.hasSuffix("/usage/completions") {
            return okResponse(#"{"data":[{"results":[{"project_id":"proj_a","input_tokens":900,"output_tokens":100}]}],"has_more":false}"#)
        }
        return okResponse(#"{"data":[{"id":"proj_a","name":"Agents"},{"id":"proj_b","name":"Website"}],"has_more":false}"#)
    }

    func testCombinesCostPagesTokensAndProjectNames() async throws {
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
        XCTAssertEqual(breakdown?.models.map(\.model), ["Agents", "Website"])
        XCTAssertTrue(http.requests.allSatisfy { $0.headers["Authorization"] == "Bearer sk-admin-test" })
        let costQuery = try XCTUnwrap(http.requests.first?.url.query)
        XCTAssertTrue(costQuery.contains("group_by=project_id"))
        XCTAssertTrue(costQuery.contains("bucket_width=1d"))
    }

    func testReusesTheRowUntilTheIntervalPassesOrTheKeyChanges() async {
        let clock = Clock()
        let (usage, http) = usage(clock: clock, handler: Self.handler)
        func costCalls() -> Int { http.requests.filter { $0.url.path.hasSuffix("/costs") }.count }

        _ = await usage.current()
        XCTAssertEqual(costCalls(), 2)

        clock.now += 7_000
        let cached = await usage.current()
        XCTAssertNotNil(cached.line)
        XCTAssertEqual(costCalls(), 2)

        clock.now += 200
        _ = await usage.current()
        XCTAssertEqual(costCalls(), 4)
        // Project names are kept for a day.
        XCTAssertEqual(http.requests.filter { $0.url.path.hasSuffix("/projects") }.count, 1)

        usage.invalidate()
        _ = await usage.current()
        XCTAssertEqual(costCalls(), 6)
    }

    func testRemovingTheKeyKeepsTheProjectNamesButInvalidateForgetsThem() async {
        let path = OpenAIAPIAuthStore.configPath(cardID: "codex@ab12cd34")
        let files = FakeFiles([path: #"{"apiKey":"sk-admin-test"}"#])
        let (usage, http) = usage(files: files, handler: Self.handler)
        func calls(_ suffix: String) -> Int { http.requests.filter { $0.url.path.hasSuffix(suffix) }.count }
        let first = await usage.current()
        XCTAssertNotNil(first.line)

        let key = files.files.removeValue(forKey: path)
        let withoutKey = await usage.current()
        XCTAssertEqual(withoutKey, OpenAIAPIUsage.Result())

        files.files[path] = key
        let restored = await usage.current()
        XCTAssertEqual(restored, first)
        XCTAssertEqual(calls("/costs"), 4, "the row itself is asked for again")
        XCTAssertEqual(calls("/projects"), 1, "names stay valid for a day")

        usage.invalidate()
        _ = await usage.current()
        XCTAssertEqual(calls("/projects"), 2)
    }

    func testFailureKeepsTheLastRowAndWarns() async {
        let clock = Clock()
        let failing = FailSwitch()
        let (usage, _) = usage(clock: clock) { request in
            if failing.on { return HTTPResponse(statusCode: 500, headers: [:], body: Data()) }
            return try await Self.handler(request)
        }

        let first = await usage.current()
        failing.on = true
        clock.now += 8_000
        let second = await usage.current()

        XCTAssertNotNil(first.line)
        XCTAssertEqual(second.line, first.line)
        XCTAssertEqual(second.warning, "API Usage: OpenAI request failed (HTTP 500).")
    }

    func testTokenAndProjectFailuresStillShowDollars() async throws {
        let (usage, _) = usage { request in
            if request.url.path.hasSuffix("/costs") {
                return okResponse(#"{"data":[{"results":[{"project_id":"proj_a","amount":{"value":3}}]}],"has_more":false}"#)
            }
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }

        let result = await usage.current()

        guard case .values(_, let values, _, _, _, let breakdown) = try XCTUnwrap(result.line) else {
            return XCTFail("expected a values line")
        }
        XCTAssertNil(result.warning)
        XCTAssertEqual(values, [MetricValue(number: 3, kind: .dollars)])
        XCTAssertEqual(breakdown?.models.map(\.model), ["proj_a"])
    }

    func testRejectedKeyWarnsAndNoKeyShowsNothing() async {
        let (rejected, _) = usage { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        let rejectedResult = await rejected.current()
        XCTAssertNil(rejectedResult.line)
        XCTAssertEqual(rejectedResult.warning, "API Usage: \(OpenAIAPIAuthError.invalidKey.localizedDescription)")

        let (missing, http) = usage(files: FakeFiles()) { _ in okResponse("{}") }
        let missingResult = await missing.current()
        XCTAssertEqual(missingResult, OpenAIAPIUsage.Result())
        XCTAssertTrue(http.requests.isEmpty)
    }
}

final class OpenAIAPIAuthStoreTests: XCTestCase {
    func testEachCodexCardReadsItsOwnKeyAndIgnoresTheEnvironment() throws {
        let files = FakeFiles()
        let environment = FakeEnvironment(["OPENAI_ADMIN_KEY": "sk-admin-env", "OPENAI_API_KEY": "sk-proj-env"])
        let first = OpenAIAPIAuthStore(cardID: "codex@aaaa0001", files: files, environment: environment)
        let second = OpenAIAPIAuthStore(cardID: "codex@bbbb0002", files: files, environment: environment)

        XCTAssertNil(first.currentAPIKey())
        try first.saveAPIKey("sk-admin-first")

        XCTAssertEqual(first.currentAPIKey(), "sk-admin-first")
        XCTAssertNil(second.currentAPIKey())
        XCTAssertNotNil(files.files["~/.config/hopusage/openai-api/codex@aaaa0001.json"])
    }

    func testDefaultRefreshIntervalIsTwoHours() {
        XCTAssertEqual(APIProviderRefreshSetting.fallback.interval, 2 * 60 * 60)
    }

    func testSettingsArePerCardAndResetTogether() {
        let suite = "apiUsageSettings.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(15, forKey: OpenAIAPIPeriodSetting.key(cardID: "codex@aaaa0001"))
        defaults.set("4h", forKey: APIProviderRefreshSetting.key(cardID: "codex@aaaa0001"))
        defaults.set("keep", forKey: "openusage.other")

        XCTAssertEqual(OpenAIAPIPeriodSetting.key(cardID: "codex@aaaa0001"), "openusage.openaiAPI.periodStartDay.codex@aaaa0001")
        XCTAssertNotEqual(OpenAIAPIPeriodSetting.key(cardID: "codex@aaaa0001"), OpenAIAPIPeriodSetting.key(cardID: "codex@bbbb0002"))

        APIUsageSettings.removeAll(from: defaults)

        XCTAssertNil(defaults.object(forKey: OpenAIAPIPeriodSetting.key(cardID: "codex@aaaa0001")))
        XCTAssertNil(defaults.object(forKey: APIProviderRefreshSetting.key(cardID: "codex@aaaa0001")))
        XCTAssertEqual(defaults.string(forKey: "openusage.other"), "keep")
    }
}

private final class FailSwitch: @unchecked Sendable {
    var on = false
}

private func okResponse(_ json: String) -> HTTPResponse {
    HTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
}

/// A Costs total is only a total when every page was read. A cursor that repeats, a page that says
/// there is more but gives no cursor, or running out of the page budget must fail the fetch instead
/// of passing off part of the period as all of it.
final class OpenAIAPIPaginationTests: XCTestCase {
    private func client(_ pages: @escaping @Sendable (String?) -> String) -> OpenAIAPIUsageClient {
        OpenAIAPIUsageClient(http: RoutingHTTPClient { request in
            let page = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "page" }?.value
            return okResponse(pages(page))
        })
    }

    private nonisolated static func bucket(_ value: Double) -> String {
        #"{"results":[{"project_id":"p","amount":{"value":\#(value)}}]}"#
    }

    func testTwoPagesAreReadCompletely() async throws {
        let buckets = try await client { page in
            page == nil
                ? #"{"data":[\#(Self.bucket(1))],"has_more":true,"next_page":"c2"}"#
                : #"{"data":[\#(Self.bucket(2))],"has_more":false}"#
        }.fetchCosts(since: Date(timeIntervalSince1970: 0), apiKey: "k")
        XCTAssertEqual(OpenAIAPIUsageMapper.costsByProject(buckets), ["p": 3])
    }

    func testARepeatedCursorFailsInsteadOfReturningAPartialTotal() async {
        let pages = client { _ in #"{"data":[\#(Self.bucket(1))],"has_more":true,"next_page":"same"}"# }
        await assertIncomplete { try await pages.fetchCosts(since: Date(timeIntervalSince1970: 0), apiKey: "k") }
    }

    func testMoreWithoutACursorFails() async {
        let pages = client { _ in #"{"data":[\#(Self.bucket(1))],"has_more":true}"# }
        await assertIncomplete { try await pages.fetchCosts(since: Date(timeIntervalSince1970: 0), apiKey: "k") }
    }

    func testProjectsAdvanceByLastIDAndRejectAnEmptyCursor() async {
        let http = RoutingHTTPClient { request in
            if request.url.query?.contains("after=first") == true {
                return okResponse(#"{"data":[],"has_more":true,"last_id":""}"#)
            }
            return okResponse(#"{"data":[],"has_more":true,"last_id":"first"}"#)
        }
        do {
            _ = try await OpenAIAPIUsageClient(http: http).fetchProjectNames(apiKey: "k")
            XCTFail("The project list was incomplete")
        } catch {
            XCTAssertEqual(error as? OpenAIAPIUsageError, .incompleteResults)
        }
        XCTAssertEqual(http.requests.count, 2)
        XCTAssertTrue(http.requests.last?.url.query?.contains("after=first") == true)
    }

    func testAnthropicRejectsRepeatedCursorsWithItsOwnError() async {
        let http = RoutingHTTPClient { _ in okResponse(#"{"data":[],"has_more":true,"next_page":"same"}"#) }
        do {
            _ = try await ClaudeAPIUsageClient(http: http).fetchCosts(since: Date(), apiKey: "k")
            XCTFail("The cost report was incomplete")
        } catch {
            XCTAssertEqual(error as? ClaudeAPIUsageError, .incompleteResults)
        }
        XCTAssertEqual(http.requests.count, 2)
    }

    func testRunningOutOfPagesFails() async {
        let pages = client { page in
            let next = (Int(page ?? "0") ?? 0) + 1
            return #"{"data":[\#(Self.bucket(1))],"has_more":true,"next_page":"\#(next)"}"#
        }
        await assertIncomplete { try await pages.fetchCosts(since: Date(timeIntervalSince1970: 0), apiKey: "k") }
    }

    private func assertIncomplete(_ fetch: () async throws -> [[String: Any]], line: UInt = #line) async {
        do {
            let buckets = try await fetch()
            XCTFail("expected a failure, got \(OpenAIAPIUsageMapper.costsByProject(buckets))", line: line)
        } catch {
            XCTAssertEqual(error as? OpenAIAPIUsageError, .incompleteResults, line: line)
        }
    }
}
