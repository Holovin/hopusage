import XCTest
@testable import OpenUsage

/// The CLI runs as its own process and passes the app's defaults suite in. Every setting a
/// refresh reads at fetch time must come from that suite, not from the CLI's own `.standard` domain.
@MainActor
final class CLIDefaultsDomainTests: XCTestCase {
    private func suite() -> UserDefaults {
        let name = "CLIDefaultsDomainTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testCatalogCardsReadTheirSettingsFromTheGivenSuite() throws {
        let defaults = suite()
        defaults.set("gpt-5.6-sol", forKey: CodexFallbackModelSetting.key)
        defaults.set(APIProviderRefreshSetting.fifteenMinutes.rawValue, forKey: APIProviderRefreshSetting.key(cardID: "opencode"))
        XCTAssertNil(UserDefaults.standard.string(forKey: CodexFallbackModelSetting.key), "precondition: .standard holds none")

        let providers = ProviderCatalog.make(defaults: defaults)
        let codex = try XCTUnwrap(providers.first { $0.provider.id == "codex" } as? CodexProvider)
        let openCode = try XCTUnwrap(providers.first { $0.provider.id == "opencode" } as? OpenCodeProvider)

        XCTAssertEqual(codex.fallbackModel(), "gpt-5.6-sol")
        XCTAssertEqual(openCode.consoleUsage.refreshInterval(), 15 * 60)
    }
}
