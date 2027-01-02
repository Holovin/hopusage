import XCTest
@testable import OpenUsage

/// Re-review of item 20: a forced CLI read (`UsageReader.read(force: true)`) on the app's own
/// defaults suite must use that suite's Codex Fallback Model in the snapshot it saves to the shared cache.
@MainActor
final class UsageReaderSettingsTests: XCTestCase {
    private let reference = "gpt-5.6-sol"
    private let now = OpenUsageISO8601.date(from: "2099-02-20T16:00:00.000Z")!

    func testForcedReadUsesTheSuitesFallbackModelInTheSavedSnapshot() async throws {
        let name = "UsageReaderSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        defaults.set(reference, forKey: CodexFallbackModelSetting.key)
        XCTAssertNil(UserDefaults.standard.string(forKey: CodexFallbackModelSetting.key), "precondition: .standard holds none")

        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent("reader-settings-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: sessions) }
        let file = sessions.appendingPathComponent("s/session.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        {"type":"message","id":"p1","timestamp":"2099-02-20T14:00:00.000Z","message":{"role":"assistant","provider":"openai-codex","model":"unlisted-pi","usage":{"input":100,"output":50,"cacheRead":0,"cacheWrite":0,"totalTokens":150}}}

        """.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

        let pricing = ModelPricing(
            supplement: PricingSupplement(
                pricing: [reference: ModelRates(inputPerMillion: 5, outputPerMillion: 30, cacheWritePerMillion: 5, cacheReadPerMillion: 0.5)],
                fallbackModels: ["codex": [reference]]
            ),
            primary: PricingCatalog(entries: [:]), secondary: PricingCatalog()
        )
        let clock = now
        // Settings are read the way the catalog reads them: from the suite passed in, at fetch time.
        let codex = CodexProvider(
            authStore: CodexAuthStore(
                environment: FakeEnvironment(["CODEX_HOME": "/tmp/codex-home"]),
                files: FakeFiles(["/tmp/codex-home/auth.json": #"{"tokens":{"access_token":"token"}}"#]),
                keychain: FakeKeychain()
            ),
            usageClient: CodexUsageClient(http: FakeHTTPClient(response: HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8)))),
            logUsageScanner: CodexLogFixture.scanner(home: nil),
            piUsageScanner: PiUsageScanner(
                environment: FakeEnvironment(["PI_CODING_AGENT_SESSION_DIR": sessions.path]),
                homeDirectory: { FileManager.default.temporaryDirectory },
                incrementalScanner: IncrementalJSONLScanner<PiUsageScanner.Entry>()
            ),
            openCodeUsageScanner: OpenCodeCodexUsageScanner(
                authStore: openCodeAuthStore(files: FakeFiles()), sqlite: OpenCodeFakeSQLite(), databasePaths: { [] }
            ),
            now: { clock },
            pricing: { pricing },
            fallbackModel: { CodexFallbackModelSetting.current(defaults: defaults) }
        )

        _ = try await UsageReader(userDefaults: defaults, providers: [codex]).read(providerID: "codex", force: true)

        // The snapshot the CLI saved to the shared cache carries the setting.
        let saved = try XCTUnwrap(ProviderSnapshotCache(userDefaults: defaults).loadSnapshots(providerIDs: ["codex"])["codex"])
        XCTAssertEqual(saved.usageHistory?.fallbackPricingModelsByDay?["2099-02-20"], [reference])
    }
}
