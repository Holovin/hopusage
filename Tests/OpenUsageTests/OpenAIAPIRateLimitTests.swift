import Foundation
import XCTest
@testable import OpenUsage

/// A 429 from the OpenAI organization API (Codex card's API Usage row): the log must tell a rate limit
/// from an exhausted quota, a rate limit is retried soon instead of after the full refresh interval,
/// and a single rate limit with a good row on screen doesn't flag the card.
@MainActor
final class OpenAIAPIRateLimitTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_795_000_000)
    }

    /// What the costs endpoint answers next; everything else succeeds.
    private final class CostsAnswer: @unchecked Sendable {
        var limited: (code: String, retryAfter: String?)?
        /// Any other failure status, checked before `limited`.
        var failedStatus: Int?
    }

    nonisolated private static let orgSecret = "org-SECRETSECRET"

    nonisolated private static func respond(_ request: HTTPRequest, _ answer: CostsAnswer) -> HTTPResponse {
        let path = request.url.path
        if path.hasSuffix("/costs"), let status = answer.failedStatus {
            return HTTPResponse(statusCode: status, headers: [:], body: Data())
        }
        if path.hasSuffix("/costs"), let limited = answer.limited {
            var headers: [String: String] = [:]
            if let retryAfter = limited.retryAfter { headers["retry-after"] = retryAfter }
            let body = #"{"error":{"message":"Rate limit reached for \#(orgSecret) on requests","type":"requests","param":null,"code":"\#(limited.code)"}}"#
            return HTTPResponse(statusCode: 429, headers: headers, body: Data(body.utf8))
        }
        let json = path.hasSuffix("/projects")
            ? #"{"data":[{"id":"p","name":"Agents"}],"has_more":false}"#
            : #"{"data":[{"results":[{"project_id":"p","amount":{"value":3},"input_tokens":1,"output_tokens":1}]}],"has_more":false}"#
        return HTTPResponse(statusCode: 200, headers: [:], body: Data(json.utf8))
    }

    private func usage(clock: Clock, answer: CostsAnswer) -> (OpenAIAPIUsage, RoutingHTTPClient) {
        let http = RoutingHTTPClient { Self.respond($0, answer) }
        let usage = OpenAIAPIUsage(
            cardID: "codex",
            authStore: OpenAIAPIAuthStore(
                cardID: "codex",
                files: FakeFiles([OpenAIAPIAuthStore.configPath(cardID: "codex"): #"{"apiKey":"sk-admin-test"}"#]),
                environment: FakeEnvironment()
            ),
            usageClient: OpenAIAPIUsageClient(http: http),
            periodStartDay: { 1 },
            refreshInterval: { 7_200 },
            now: { clock.now }
        )
        return (usage, http)
    }

    private func costCalls(_ http: RoutingHTTPClient) -> Int {
        http.requests.filter { $0.url.path.hasSuffix("/costs") }.count
    }

    private func captureLogs(_ operation: () async -> Void) async -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenAIAPIRateLimitTests.\(UUID().uuidString)", isDirectory: true)
        let sink = LogFile(directory: directory, fileName: "HopUsage.log")
        sink.open()
        let originalSink = AppLog.sink
        AppLog.sink = sink
        AppLog.reloadLevel(.debug)
        defer {
            AppLog.sink = originalSink
            AppLog.reloadLevel()
            try? FileManager.default.removeItem(at: directory)
        }
        await operation()
        return (try? String(contentsOf: directory.appendingPathComponent("HopUsage.log"), encoding: .utf8)) ?? ""
    }

    // MARK: 1. The log tells a rate limit from an exhausted quota

    func testA429LogsOpenAIsErrorCodeAndRetryAfterButNotTheMessage() async {
        let clock = Clock()
        let answer = CostsAnswer()
        answer.limited = ("rate_limit_exceeded", "120")
        let (usage, _) = usage(clock: clock, answer: answer)

        let logs = await captureLogs { _ = await usage.current() }

        XCTAssertTrue(logs.contains("rate_limit_exceeded"), logs)
        XCTAssertTrue(logs.contains("Retry-After 120"), logs)
        XCTAssertFalse(logs.contains(Self.orgSecret), "OpenAI's message can name the organization; it stays out of the log")
    }

    func testAnExhaustedQuotaIsNamedInTheWarning() async {
        let clock = Clock()
        let answer = CostsAnswer()
        answer.limited = ("insufficient_quota", nil)
        let (usage, _) = usage(clock: clock, answer: answer)

        let result = await usage.current()

        XCTAssertEqual(result.warning, "API Usage: OpenAI request failed (HTTP 429, insufficient_quota).")
    }

    // MARK: 2. A rate limit is retried soon, not after the full interval

    func testARateLimitIsRetriedAfterRetryAfter() async {
        let clock = Clock()
        let answer = CostsAnswer()
        let (usage, http) = usage(clock: clock, answer: answer)
        _ = await usage.current()
        answer.limited = ("rate_limit_exceeded", "120")
        clock.now += 8_000
        _ = await usage.current()
        let afterLimit = costCalls(http)
        answer.limited = nil

        clock.now += 100
        _ = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit, "OpenAI asked to wait 120 seconds")

        clock.now += 30
        let recovered = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit + 1, "asked again once Retry-After passed, not two hours later")
        XCTAssertNil(recovered.warning)
    }

    func testARateLimitWithoutRetryAfterIsRetriedInFifteenMinutes() async {
        let clock = Clock()
        let answer = CostsAnswer()
        answer.limited = ("rate_limit_exceeded", nil)
        let (usage, http) = usage(clock: clock, answer: answer)
        _ = await usage.current()
        let afterLimit = costCalls(http)

        clock.now += 14 * 60
        _ = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit)

        clock.now += 2 * 60
        _ = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit + 1)
    }

    func testARetryAfterLongerThanTheRefreshIntervalIsCappedAtTheInterval() async {
        let clock = Clock()
        let answer = CostsAnswer()
        answer.limited = ("rate_limit_exceeded", "100000")
        let (usage, http) = usage(clock: clock, answer: answer)
        _ = await usage.current()
        let afterLimit = costCalls(http)

        clock.now += 7_199
        _ = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit)

        clock.now += 1
        _ = await usage.current()
        XCTAssertEqual(costCalls(http), afterLimit + 1)
    }

    // MARK: 3. A single rate limit over a good row is not flagged

    func testASingleRateLimitKeepsTheRowWithoutAWarningAndARepeatWarns() async {
        let clock = Clock()
        let answer = CostsAnswer()
        let (usage, _) = usage(clock: clock, answer: answer)
        let good = await usage.current()
        answer.limited = ("rate_limit_exceeded", "60")

        clock.now += 8_000
        let first = await usage.current()
        XCTAssertEqual(first.line, good.line)
        XCTAssertNil(first.warning, "one rate limit over a good row is only logged")

        clock.now += 61
        let second = await usage.current()
        XCTAssertEqual(second.line, good.line)
        XCTAssertEqual(second.warning, "API Usage: OpenAI request failed (HTTP 429, rate_limit_exceeded).")
    }

    func testARateLimitWithNothingOnScreenWarnsAtOnce() async {
        let clock = Clock()
        let answer = CostsAnswer()
        answer.limited = ("rate_limit_exceeded", nil)
        let (usage, _) = usage(clock: clock, answer: answer)

        let result = await usage.current()

        XCTAssertNil(result.line)
        XCTAssertEqual(result.warning, "API Usage: OpenAI request failed (HTTP 429, rate_limit_exceeded).")
    }

    func testAnExhaustedQuotaOverAGoodRowWarnsAtOnce() async {
        let clock = Clock()
        let answer = CostsAnswer()
        let (usage, _) = usage(clock: clock, answer: answer)
        let good = await usage.current()
        answer.limited = ("insufficient_quota", nil)

        clock.now += 8_000
        let result = await usage.current()

        XCTAssertNotNil(good.line)
        XCTAssertEqual(result.line, good.line)
        XCTAssertEqual(result.warning, "API Usage: OpenAI request failed (HTTP 429, insufficient_quota).")
    }

    func testAnotherFailureBetweenRateLimitsStartsTheCountAgain() async {
        let clock = Clock()
        let answer = CostsAnswer()
        let (usage, _) = usage(clock: clock, answer: answer)
        let good = await usage.current()
        answer.limited = ("rate_limit_exceeded", "60")

        clock.now += 8_000
        let first = await usage.current()
        XCTAssertNil(first.warning)

        answer.failedStatus = 500
        clock.now += 61
        let failed = await usage.current()
        XCTAssertEqual(failed.warning, "API Usage: OpenAI request failed (HTTP 500).")

        answer.failedStatus = nil
        clock.now += 8_000
        let second = await usage.current()
        XCTAssertNotNil(good.line)
        XCTAssertEqual(second.line, good.line)
        XCTAssertNil(second.warning, "the 500 in between ended the run of rate limits")
    }

    func testRetryAfterAsAnHTTPDateIsReadAsSecondsFromNow() {
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let response = HTTPResponse(
            statusCode: 429, headers: ["retry-after": formatter.string(from: now.addingTimeInterval(90))],
            body: Data(#"{"error":{"code":null,"type":"requests"}}"#.utf8)
        )

        let details = OpenAIAPIUsageClient.failureDetails(response, now: now)

        XCTAssertEqual(details.retryAfter, 90)
        XCTAssertNil(details.code)
        XCTAssertEqual(details.type, "requests")
    }
}
