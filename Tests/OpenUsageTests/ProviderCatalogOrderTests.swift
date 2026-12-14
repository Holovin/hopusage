import XCTest
@testable import OpenUsage

/// Fork: the owner's default provider order, which seeds a fresh layout and Reset All Customization.
@MainActor
final class ProviderCatalogOrderTests: XCTestCase {
    func testDefaultProviderOrder() {
        let defaults = UserDefaults(suiteName: "ProviderCatalogOrderTests.\(UUID().uuidString)")!
        XCTAssertEqual(ProviderCatalog.make(defaults: defaults).map(\.provider.id), [
            "claude", "codex", "antigravity", "opencode", "copilot-cli", "cursor",
            "copilot", "devin", "grok", "ollama", "openrouter", "zai"
        ])
    }
}
