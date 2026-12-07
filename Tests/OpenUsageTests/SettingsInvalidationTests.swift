import XCTest
@testable import OpenUsage

/// Re-review of items 18 and 23: a result computed for an old setting must never be published once
/// the setting changed — also when the change lands during the last owner read, and when a Codex
/// background scan that started with the old Fallback Model finishes after Reset All Settings.
@MainActor
final class SettingsInvalidationTests: XCTestCase {
    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// Answers with the period that is current when the request is made.
    private final class PeriodEcho: ProviderRuntime {
        let provider = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let widgetDescriptors: [WidgetDescriptor] = []
        let period: Box<Int>
        init(_ period: Box<Int>) { self.period = period }
        func refresh() async -> ProviderSnapshot {
            ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: "period-\(period.value)",
                             lines: [.text(label: "API Usage", value: "x")], refreshedAt: Date())
        }
        func hasLocalCredentials() async -> Bool { true }
    }

    /// Holds the second owner read until the test lets it go.
    private final class OwnerGate {
        var calls = 0
        var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }
        func resolve(_: String) async -> String? {
            calls += 1
            if calls == 2 { await withCheckedContinuation { held = $0 } }
            return "acct-a"
        }
        func release() { held?.resume(); held = nil }
    }

    func testAPeriodChangeDuringTheLastOwnerReadDropsTheOldAnswer() async throws {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let period = Box(1)
        let runtime = PeriodEcho(period)
        let gate = OwnerGate()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "s", ttl: 600)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: []), providers: [runtime],
            cache: cache, defaults: defaults,
            providerIdentityKeys: ["codex": "acct-a"], currentIdentityKey: { await gate.resolve($0) }
        )
        var published: [String] = []
        store.onRefreshOutcome = { id, outcome, _, _ in
            if outcome == .refreshed { published.append(store.localSnapshots[id]?.plan ?? "nil") }
        }

        let first = Task { await store.refresh(providerID: "codex", force: true) }
        while !gate.isHolding { await Task.yield() }
        period.value = 2
        let queued = store.refreshAfterSettingsChange(providerID: "codex")
        gate.release()
        _ = await first.value
        await queued.value

        XCTAssertEqual(published, ["period-2"], "the answer for period 1 must never be published")
        XCTAssertEqual(store.localSnapshots["codex"]?.plan, "period-2")
        XCTAssertEqual(cache.loadSnapshots(providerIDs: ["codex"])["codex"]?.plan, "period-2")
    }

    // MARK: - Codex Fallback Model reset during a background scan

    private let reference = "gpt-5.6-sol"
    private let now = OpenUsageISO8601.date(from: "2099-02-20T16:00:00.000Z")!

    private func codexProvider(defaults: UserDefaults, sessions: URL) throws -> CodexProvider {
        let line = """
        {"type":"message","id":"p1","timestamp":"2099-02-20T14:00:00.000Z","message":{"role":"assistant","provider":"openai-codex","model":"unlisted-pi","usage":{"input":100,"output":50,"cacheRead":0,"cacheWrite":0,"totalTokens":150}}}

        """
        let file = sessions.appendingPathComponent("s/session.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try line.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        let pricing = ModelPricing(
            supplement: PricingSupplement(
                pricing: [reference: ModelRates(inputPerMillion: 5, outputPerMillion: 30, cacheWritePerMillion: 5, cacheReadPerMillion: 0.5)],
                fallbackModels: ["codex": [reference]]
            ),
            primary: PricingCatalog(entries: [:]), secondary: PricingCatalog()
        )
        return CodexProvider(
            localHistoryWait: .zero,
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
            now: { [now] in now },
            pricing: { pricing },
            fallbackModel: { CodexFallbackModelSetting.current(defaults: defaults) }
        )
    }

    func testAScanStartedWithTheOldFallbackIsNotPublishedAfterReset() async throws {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent("fallback-reset-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: sessions) }
        defaults.set(reference, forKey: CodexFallbackModelSetting.key)
        let provider = try codexProvider(defaults: defaults, sessions: sessions)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "s", ttl: 600)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider.provider], descriptors: provider.widgetDescriptors),
            providers: [provider], cache: cache, defaults: defaults
        )

        // The scan starts with the old Fallback Model and outlives this refresh's wait.
        await store.refresh(providerID: "codex", force: true)
        XCTAssertNil(store.localSnapshots["codex"]?.usageHistory, "precondition: the scan was still running")
        try await Task.sleep(for: .milliseconds(500))

        for task in CodexFallbackModelSetting.reset(defaults: defaults, dataStore: store, cardIDs: ["codex"]) {
            await task.value
        }

        XCTAssertNil(store.localSnapshots["codex"]?.usageHistory?.fallbackPricingModelsByDay,
                     "a scan priced with the old fallback must not be published after the reset")
        XCTAssertNil(cache.loadSnapshots(providerIDs: ["codex"])["codex"]?.usageHistory?.fallbackPricingModelsByDay)

        // The scan for None completes and is published on the next pass.
        try await Task.sleep(for: .milliseconds(500))
        await store.refresh(providerID: "codex", force: true)
        let history = try XCTUnwrap(store.localSnapshots["codex"]?.usageHistory)
        XCTAssertNil(history.fallbackPricingModelsByDay)
        XCTAssertEqual(history.unknownModelsByDay["2099-02-20"], ["unlisted-pi"])
    }
}
