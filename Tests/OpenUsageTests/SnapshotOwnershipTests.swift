import XCTest
@testable import OpenUsage

/// A snapshot and the history carried with it must belong to the account that actually produced
/// them, not to the account resolved when the app launched.
@MainActor
final class SnapshotOwnershipTests: XCTestCase {
    private func makeUserDefaults() -> UserDefaults {
        let suiteName = "SnapshotOwnershipTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    private final class ScriptedRuntime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var next: [ProviderSnapshot]
        var beforeReturn: (() -> Void)?

        init(provider: Provider, descriptors: [WidgetDescriptor] = [], snapshots: [ProviderSnapshot]) {
            self.provider = provider
            self.widgetDescriptors = descriptors
            self.next = snapshots
        }

        func refresh() async -> ProviderSnapshot {
            beforeReturn?()
            return next.removeFirst()
        }

        func hasLocalCredentials() async -> Bool { true }
    }

    private func codexSnapshot(plan: String) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: "codex", displayName: "Codex", plan: plan,
            lines: [.progress(label: "Session", used: 10, limit: 100, format: .percent)],
            refreshedAt: Date()
        )
    }

    /// Launch on A → the user switches to B and a refresh runs → back on A → relaunch. B's snapshot
    /// must not paint under A just because the launch identity A was used as the stamp.
    func testCodexSnapshotFetchedAfterSwitchingAccountsIsStampedWithThatAccount() async {
        let defaults = makeUserDefaults()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let runtime = ScriptedRuntime(provider: codex, snapshots: [codexSnapshot(plan: "B's plan")])
        let firstLaunch = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex], descriptors: []),
            providers: [runtime], cache: cache, defaults: defaults,
            providerIdentityKeys: ["codex": "acct-a"],
            currentIdentityKey: { _ in "acct-b" }
        )

        let outcome = await firstLaunch.refresh(providerID: "codex", force: true)
        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), "acct-b")

        let relaunchOnA = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex], descriptors: []),
            providers: [], cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults, providerIdentityKeys: ["codex": "acct-a"]
        )
        XCTAssertNil(relaunchOnA.localSnapshots["codex"], "B's snapshot must not paint under account A")
    }

    /// The owner changing while the request was in flight means the answer may belong to either
    /// account: it is dropped instead of being published and stamped with a guess.
    func testCodexResultIsDroppedWhenTheAccountChangesMidRefresh() async {
        let defaults = makeUserDefaults()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let codex = Provider(id: "codex", displayName: "Codex", icon: .providerMark("codex"))
        let runtime = ScriptedRuntime(provider: codex, snapshots: [codexSnapshot(plan: "A's plan")])
        var current = "acct-a"
        runtime.beforeReturn = { current = "acct-b" }
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex], descriptors: []),
            providers: [runtime], cache: cache, defaults: defaults,
            providerIdentityKeys: ["codex": "acct-a"],
            currentIdentityKey: { _ in current }
        )

        let outcome = await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(outcome, .skipped)
        XCTAssertNil(store.localSnapshots["codex"])
        XCTAssertNil(cache.loadSnapshots(providerIDs: ["codex"])["codex"])
    }

    /// Same email, different ChatGPT workspaces: the stamps are distinct, so one never stands in
    /// for the other.
    func testSameEmailDifferentAccountIDsAreDifferentOwners() {
        let personal = CodexAccountIdentity(accountID: "workspace-a", email: "me@example.com")!
        let team = CodexAccountIdentity(accountID: "workspace-b", email: "me@example.com")!
        XCTAssertNotEqual(personal.key, team.key)
        XCTAssertNotEqual(personal.accountID, team.accountID)
    }

    /// Cursor A → B: B's quota arrives while B's spend history is still pending. A's spend and model
    /// list must not be carried next to B's quota.
    func testCursorHistoryOfThePreviousAccountIsNotCarriedToTheNextOne() async throws {
        let defaults = makeUserDefaults()
        let cursor = CursorProvider()
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-12-03", totalTokens: 1_000, costUSD: 5)
        ]))
        var accountA = ProviderSnapshot(
            providerID: "cursor", displayName: "Cursor",
            lines: [.progress(label: "Total usage", used: 10, limit: 100, format: .percent)],
            usageHistory: history
        )
        accountA.producedByAccount = "user-a"
        var accountB = ProviderSnapshot(
            providerID: "cursor", displayName: "Cursor",
            lines: [.progress(label: "Total usage", used: 70, limit: 100, format: .percent)]
        )
        accountB.producedByAccount = "user-b"
        var accountBAgain = accountB
        accountBAgain.lines = [.progress(label: "Total usage", used: 71, limit: 100, format: .percent)]
        let runtime = ScriptedRuntime(
            provider: cursor.provider, descriptors: cursor.widgetDescriptors,
            snapshots: [accountA, accountB]
        )
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [cursor.provider], descriptors: cursor.widgetDescriptors),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )
        let descriptor = try XCTUnwrap(WidgetRegistry(providers: [cursor.provider], descriptors: cursor.widgetDescriptors)
            .historyDescriptorsByProvider["cursor"])
        _ = descriptor

        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, history)

        _ = await store.refresh(providerID: "cursor", force: true)
        XCTAssertNil(store.localSnapshots["cursor"]?.usageHistory, "A's history must not ride along with B's quota")
    }

    /// Same account, scan miss: the last-good history is still kept, as before.
    func testCursorHistoryIsStillKeptAcrossAScanMissForTheSameAccount() async {
        let defaults = makeUserDefaults()
        let cursor = CursorProvider()
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "2026-12-03", totalTokens: 1_000, costUSD: 5)
        ]))
        var first = ProviderSnapshot(
            providerID: "cursor", displayName: "Cursor",
            lines: [.progress(label: "Total usage", used: 10, limit: 100, format: .percent)],
            usageHistory: history
        )
        first.producedByAccount = "user-a"
        var second = first
        second.usageHistory = nil
        let runtime = ScriptedRuntime(provider: cursor.provider, descriptors: cursor.widgetDescriptors, snapshots: [first, second])
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [cursor.provider], descriptors: cursor.widgetDescriptors),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults
        )

        _ = await store.refresh(providerID: "cursor", force: true)
        _ = await store.refresh(providerID: "cursor", force: true)

        XCTAssertEqual(store.localSnapshots["cursor"]?.usageHistory, history)
    }
}

@MainActor
final class ProviderOwnerResolverTests: XCTestCase {
    func testPlainCodexCardFollowsTheLoginAtItsDefaultHome() async {
        let files = FakeFiles(["/home/.codex/auth.json": CodexSwapAccountTests.credential(
            CodexAccountIdentity(accountID: "workspace-b", email: "me@example.com")!, token: "b"
        )])
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment(["CODEX_HOME": "/home/.codex"]),
            files: files, keychain: FakeKeychain(), homeDirectory: { URL(fileURLWithPath: "/home") }
        )
        let resolve = ProviderOwnerResolver.live(
            identityKeysByCard: ["codex": "workspace-a", "codex-card": "workspace-c|c@example.com"],
            followsDefaultHome: ["codex"],
            observer: observer
        )

        let plain = await resolve("codex")
        let card = await resolve("codex-card")
        let cursor = await resolve("cursor")
        XCTAssertEqual(plain, "workspace-b|me@example.com")
        XCTAssertEqual(card, "workspace-c|c@example.com")
        XCTAssertNil(cursor)
    }
}
