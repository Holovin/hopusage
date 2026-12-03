import XCTest
@testable import OpenUsage

/// The CLI runs as its own process and passes the app's defaults suite in. Every setting a Codex
/// refresh reads at fetch time must come from that suite, not from the CLI's own `.standard` domain.
@MainActor
final class CLIDefaultsDomainTests: XCTestCase {
    private func suite() -> UserDefaults {
        let name = "CLIDefaultsDomainTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testCatalogCodexCardReadsFallbackModelAndAPIUsageSettingsFromTheGivenSuite() throws {
        let defaults = suite()
        defaults.set("gpt-5.6-sol", forKey: CodexFallbackModelSetting.key)
        defaults.set(17, forKey: OpenAIAPIPeriodSetting.key(cardID: "codex"))
        defaults.set(APIProviderRefreshSetting.fifteenMinutes.rawValue, forKey: APIProviderRefreshSetting.key(cardID: "codex"))
        XCTAssertNil(UserDefaults.standard.string(forKey: CodexFallbackModelSetting.key), "precondition: .standard holds none")

        let codex = try XCTUnwrap(ProviderCatalog.make(defaults: defaults).first { $0.provider.id == "codex" } as? CodexProvider)

        XCTAssertEqual(codex.fallbackModel(), "gpt-5.6-sol")
        XCTAssertEqual(codex.apiUsage.periodStartDay(), 17)
        XCTAssertEqual(codex.apiUsage.refreshInterval(), 15 * 60)
    }

    /// The fetch itself asks OpenAI for the period that starts on the suite's day.
    func testAPIUsageFetchUsesThePeriodStartFromTheGivenSuite() async throws {
        let defaults = suite()
        defaults.set(17, forKey: OpenAIAPIPeriodSetting.key(cardID: "codex"))
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let http = RoutingHTTPClient { request in
            HTTPResponse(statusCode: 200, headers: [:], body: Data(request.url.path.hasSuffix("/projects")
                ? #"{"data":[],"has_more":false}"#.utf8
                : #"{"data":[{"results":[{"project_id":"p","amount":{"value":1},"input_tokens":1,"output_tokens":1}]}],"has_more":false}"#.utf8))
        }
        let usage = OpenAIAPIUsage(
            cardID: "codex",
            authStore: OpenAIAPIAuthStore(
                cardID: "codex", files: FakeFiles([OpenAIAPIAuthStore.configPath(cardID: "codex"): #"{"apiKey":"sk-admin-test"}"#]),
                environment: FakeEnvironment()
            ),
            usageClient: OpenAIAPIUsageClient(http: http),
            defaults: defaults,
            now: { now }
        )

        let result = await usage.current()

        XCTAssertNotNil(result.line)
        let costs = try XCTUnwrap(http.requests.first { $0.url.path.hasSuffix("/costs") })
        let start = URLComponents(url: costs.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "start_time" }?.value
        XCTAssertEqual(start, String(Int(OpenAIAPIPeriod.start(day: 17, now: now).timeIntervalSince1970)))
    }
}
