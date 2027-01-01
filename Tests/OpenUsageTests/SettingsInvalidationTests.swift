import Synchronization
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

    func testOlderSettingsCannotWinAWriteEvenWithALaterTimestamp() async {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func cache() -> ProviderSnapshotCache {
            ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "s",
                                  allowsPersistedFreshness: true)
        }
        func reading(_ plan: String, _ seconds: TimeInterval) -> ProviderSnapshot {
            ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: plan, lines: [],
                             refreshedAt: Date().addingTimeInterval(seconds))
        }
        let cli = cache()
        cli.store(reading("old cached", 10))
        cli.store(ProviderSnapshot(providerID: "claude", displayName: "Claude", lines: []))
        cli.store(reading("old in flight", 20), persist: false)
        let app = cache()
        app.invalidateFreshness(providerID: "codex")
        XCTAssertNil(cache().snapshot(providerID: "codex"))
        XCTAssertNil(cache().loadSnapshots(providerIDs: ["codex"])["codex"])
        XCTAssertNotNil(cache().snapshot(providerID: "claude"))
        app.store(reading("current", 0))
        _ = await cli.persistPendingInBackground()
        XCTAssertEqual(cache().snapshot(providerID: "codex")?.plan, "current")
        XCTAssertFalse(cli.hasPendingWrite(for: "codex"))
    }

    /// Run the app side in a second XCTest process. Only these two processes use this UUID's
    /// preferences and lock file, and neither reads the installed app's cache.
    func testSettingChangeInAnotherProcessInvalidatesAWarmMirrorAndDelayedWrite() throws {
        let variable = "HOPUSAGE_SNAPSHOT_FIXTURE_ID"
        let childID = ProcessInfo.processInfo.environment[variable].flatMap(UUID.init(uuidString:))
        let id = (childID ?? UUID()).uuidString
        let suite = "SettingsInvalidationTests.\(id)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        func cache() -> ProviderSnapshotCache {
            ProviderSnapshotCache(
                userDefaults: defaults, storageKey: "s", allowsPersistedFreshness: true,
                lockURL: directory.appendingPathComponent("snapshots.lock")
            )
        }
        func reading(_ plan: String, _ seconds: TimeInterval) -> ProviderSnapshot {
            ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: plan, lines: [],
                             refreshedAt: Date().addingTimeInterval(seconds))
        }
        if childID != nil {
            let app = cache()
            XCTAssertEqual(app.snapshot(providerID: "codex")?.plan, "cached")
            app.invalidateFreshness(providerID: "codex")
            app.store(reading("new settings", 0))
            XCTAssertFalse(app.hasPendingWrite(for: "codex"))
            return
        }

        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let cli = cache()
        cli.store(reading("cached", 10))
        cli.store(reading("late", 20), persist: false)
        let child = try SystemProcessRunner().run(
            executable: "/usr/bin/env",
            arguments: [
                "-u", "XCTestConfigurationFilePath", "/usr/bin/xcrun", "xctest", "-XCTest",
                "OpenUsageTests.SettingsInvalidationTests/testSettingChangeInAnotherProcessInvalidatesAWarmMirrorAndDelayedWrite",
                Bundle(for: SettingsInvalidationTests.self).bundleURL.path
            ],
            environment: [variable: id], timeout: 30
        )
        XCTAssertEqual(child.exitCode, 0, child.stderr)
        XCTAssertNil(cli.snapshot(providerID: "codex"), "An old mirror must not serve a warm hit")
        cli.persistPending()
        XCTAssertFalse(cli.hasPendingWrite(for: "codex"))
        XCTAssertEqual(cache().snapshot(providerID: "codex")?.plan, "new settings")
    }

    func testSettingsChangedByAnotherInstanceWhileRequestIsRunning() async {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let runtime = PeriodEcho(Box(1))
        let gate = OwnerGate()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "s")
        cache.store(ProviderSnapshot(providerID: "codex", displayName: "Codex", plan: "previous", lines: []),
                    producedByIdentityKey: "acct-a")
        let cli = WidgetDataStore(
            registry: WidgetRegistry(providers: [runtime.provider], descriptors: []), providers: [runtime],
            cache: cache, defaults: defaults,
            currentIdentityKey: { await gate.resolve($0) }
        )
        XCTAssertEqual(cli.snapshots["codex"]?.plan, "previous")
        let delayed = Task { await cli.refresh(providerID: "codex", force: true) }
        while !gate.isHolding { await Task.yield() }
        let app = ProviderSnapshotCache(userDefaults: UserDefaults(suiteName: suite)!, storageKey: "s")
        app.invalidateFreshness(providerID: "codex")
        gate.release()
        let outcome = await delayed.value
        XCTAssertEqual(outcome, .skipped)
        XCTAssertNil(cli.localSnapshots["codex"])
        XCTAssertNil(cli.snapshots["codex"])
        XCTAssertNil(app.loadSnapshots(providerIDs: ["codex"])["codex"])
    }

    // MARK: - Codex Fallback Model reset during a background scan

    private let reference = "gpt-5.6-sol"
    private let now = OpenUsageISO8601.date(from: "2099-02-20T16:00:00.000Z")!

    private func codexProvider(
        defaults: UserDefaults, sessions: URL, overridePricing: (@Sendable () -> ModelPricing)? = nil
    ) throws -> CodexProvider {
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
            pricing: { overridePricing?() ?? pricing },
            fallbackModel: { CodexFallbackModelSetting.current(defaults: defaults) }
        )
    }

    func testSameFallbackLosesAndRegainsItsPriceWhileScansAreRetained() async throws {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sessions) }
        defaults.set(reference, forKey: CodexFallbackModelSetting.key)
        func priced(_ rate: Double) -> ModelPricing {
            let rates = ModelRates(inputPerMillion: rate, outputPerMillion: rate,
                                   cacheWritePerMillion: rate, cacheReadPerMillion: rate)
            return ModelPricing(supplement: PricingSupplement(
                pricing: [reference: rates], fallbackModels: ["codex": [reference]]
            ), primary: PricingCatalog(), secondary: PricingCatalog())
        }
        let feed = Mutex(priced(10))
        let provider = try codexProvider(defaults: defaults, sessions: sessions) { feed.withLock { $0 } }
        let mapped = CodexMappedUsage(plan: nil, lines: [])
        func collect() async throws -> ProviderSnapshot {
            for _ in 0..<100 {
                let snapshot = await provider.snapshot(mapped: mapped)
                if snapshot.usageHistory != nil { return snapshot }
                try await Task.sleep(for: .milliseconds(5))
            }
            return try XCTUnwrap(nil as ProviderSnapshot?, "No snapshot was collected")
        }
        let original = try await collect()
        XCTAssertNotNil(original.usageHistory?.fallbackPricingModelsByDay)
        _ = await provider.snapshot(mapped: mapped) // leave the previous estimate in flight
        feed.withLock { $0 = .empty }
        let unavailable = try await collect()
        XCTAssertNil(unavailable.usageHistory?.fallbackPricingModelsByDay)
        XCTAssertFalse(unavailable.canCarryHistory(from: original))
        feed.withLock { $0 = priced(20) }
        let restored = try await collect()
        XCTAssertFalse(restored.canCarryHistory(from: unavailable))
        XCTAssertFalse(restored.canCarryHistory(from: original))
        XCTAssertEqual(try XCTUnwrap(restored.usageHistory?.series.daily.first?.costUSD), 0.003, accuracy: 1e-9)
    }

    func testResetDoesNotRestoreAlreadyPublishedFallbackPricesWhileRecalculating() async throws {
        let suite = "SettingsInvalidationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sessions) }
        defaults.set(reference, forKey: CodexFallbackModelSetting.key)
        let provider = try codexProvider(defaults: defaults, sessions: sessions)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "s", ttl: 600)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider.provider], descriptors: provider.widgetDescriptors),
            providers: [provider], cache: cache, defaults: defaults
        )
        for _ in 0..<100 {
            await store.refresh(providerID: "codex", force: true)
            if store.localSnapshots["codex"]?.usageHistory != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(store.localSnapshots["codex"]?.usageHistory?.fallbackPricingModelsByDay)
        // A pending scan with the same selection should still keep the last good history.
        await store.refresh(providerID: "codex", force: true)
        XCTAssertNotNil(store.localSnapshots["codex"]?.usageHistory?.fallbackPricingModelsByDay)
        for task in CodexFallbackModelSetting.reset(defaults: defaults, dataStore: store, cardIDs: ["codex"]) {
            await task.value
        }
        XCTAssertNil(store.localSnapshots["codex"]?.usageHistory?.fallbackPricingModelsByDay)
        XCTAssertNil(cache.loadSnapshots(providerIDs: ["codex"])["codex"]?.usageHistory?.fallbackPricingModelsByDay)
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
