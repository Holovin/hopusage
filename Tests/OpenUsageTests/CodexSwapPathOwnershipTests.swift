import XCTest
@testable import OpenUsage

/// Re-review of item 3: xswap owns the homes its registry names, not every Codex home on a Mac that
/// has a registry. An independent `CODEX_HOME` beside a registry with a different main home (and slots
/// without a recognised identity) stays writable, while the managed main home stays read-only.
@MainActor
final class CodexSwapPathOwnershipTests: XCTestCase {
    private let identity = CodexAccountIdentity(accountID: "acct-a", email: "a@test")!

    func testIndependentDefaultHomeStaysWritableWhileTheManagedMainHomeStaysReadOnly() async throws {
        let files = FakeFiles([
            "/custom/accounts.json": #"""
            {"schemaVersion":1,"mainHome":"/test/main","accounts":[
              {"number":1,"home":"/test/slot","managed":true}
            ]}
            """#,
            "/test/independent/auth.json": CodexSwapAccountTests.credential(identity, token: "independent"),
            "/test/main/auth.json": CodexSwapAccountTests.credential(identity, token: "main"),
        ])
        let environment = FakeEnvironment(["CODEX_HOME": "/test/independent", "XSWAP_HOME": "/custom"])
        let assembly = await ProviderAccountAssembly.make(
            observer: DefaultAccountObserver(
                environment: environment, files: files, keychain: FakeKeychain(),
                homeDirectory: { URL(fileURLWithPath: "/test/user") }
            ),
            accountsStore: ProviderAccountsStore(defaults: makeScratchDefaults()),
            families: ["codex"],
            listCodexHomeDirectories: { _ in [] }
        )
        XCTAssertTrue(assembly.codexCards.isEmpty)
        // The plain card's store, built exactly as `ProviderCatalog` builds it from this assembly.
        let store = CodexAuthStore(
            environment: environment, files: files, keychain: FakeKeychain(),
            additionalAuthHomes: assembly.codex.plainAuthHomes,
            writableAuthHomes: Set(assembly.codex.plainWritableAuthHomes),
            piCredentialSources: assembly.codex.plainPiCredentialSources
        )

        var independent = try XCTUnwrap(store.loadAuth(at: "/test/independent/auth.json"))
        XCTAssertFalse(independent.readOnly, "a home the registry doesn't name is not xswap's")
        XCTAssertNotNil(independent.auth.tokens?.refreshToken)
        let onDisk = independent
        independent.auth.tokens?.accessToken = "rotated"
        XCTAssertNoThrow(try store.save(independent, replacing: onDisk))

        // Same registry, but Codex pointed at xswap's main home: that home is xswap's by path.
        let mainStore = CodexAuthStore(
            environment: FakeEnvironment(["CODEX_HOME": "/test/main", "XSWAP_HOME": "/custom"]),
            files: files, keychain: FakeKeychain()
        )
        let main = try XCTUnwrap(mainStore.loadAuth(at: "/test/main/auth.json"))
        XCTAssertTrue(main.readOnly, "xswap's main home stays read-only")
        XCTAssertNil(main.auth.tokens?.refreshToken)
    }
    // The registry's own main home as CODEX_HOME is covered by
    // `CodexSwapAccountTests.testRegistryWithoutRecognisedSlotsStillKeepsItsMainHomeReadOnly`.
}
