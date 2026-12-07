import XCTest
@testable import OpenUsage

/// Re-review of item 4: the owner stamped on a snapshot must come from how the card is bound (pinned
/// to one account, or following the default home), taken from the real assembly, and the history
/// carried over a scan miss or kept on screen after a failure must belong to the current owner.
@MainActor
final class SnapshotOwnerBindingTests: XCTestCase {
    private typealias Fixtures = CodexMultiAccountFixtures

    private final class ScriptedRuntime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var next: [ProviderSnapshot]
        var beforeReturn: (() -> Void)?

        init(provider: Provider, descriptors: [WidgetDescriptor], snapshots: [ProviderSnapshot]) {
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

    private func observer(_ files: FakeFiles) -> DefaultAccountObserver {
        DefaultAccountObserver(
            environment: FakeEnvironment([:]), files: files, keychain: FakeKeychain(),
            homeDirectory: { Fixtures.home }
        )
    }

    private func assemble(_ files: FakeFiles, directories: [String: [String]] = [:], defaults: UserDefaults) async -> ProviderAccountAssembly {
        await ProviderAccountAssembly.make(
            observer: observer(files),
            accountsStore: ProviderAccountsStore(defaults: defaults),
            families: ["codex"],
            listCodexHomeDirectories: { directories[$0] ?? [] }
        )
    }

    private func quota(_ used: Double, history: ProviderUsageHistory? = nil) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: "codex", displayName: "Codex", plan: "Plus",
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent)],
            usageHistory: history
        )
    }

    private let historyA = ProviderUsageHistory(series: DailyUsageSeries(daily: [
        DailyUsageEntry(date: "2026-12-03", totalTokens: 1_000, costUSD: 5)
    ]))

    /// The first pinned card also gets the id `codex`. A switch at the default home must not stamp
    /// that card's quota (read from its own home) with the account now signed in at the default home.
    func testPinnedCardWithThePlainIDKeepsItsOwnAccountAsOwner() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles([
            "/Users/dev/.codex/auth.json": Fixtures.codexAuth(accountID: "ACCT-A", email: "a@test"),
            "/Users/dev/.codex-work/auth.json": Fixtures.codexAuth(accountID: "ACCT-B", email: "b@test"),
        ])
        let assembly = await assemble(files, directories: ["/Users/dev": [".codex-work"]], defaults: defaults)
        let pinned = try XCTUnwrap(assembly.codexCards.first { $0.id == "codex" })
        let catalogIDs = ProviderCatalog.make(defaults: defaults, codex: assembly.codex).map(\.provider.id)
        XCTAssertTrue(catalogIDs.contains("codex"))
        XCTAssertEqual(pinned.identity.key, assembly.identityKeysByCard["codex"])

        let resolver = ProviderOwnerResolver.live(
            identityKeysByCard: assembly.identityKeysByCard,
            followsDefaultHome: assembly.cardsFollowingDefaultHome,
            observer: observer(files)
        )
        let codex = CodexProvider.makeProvider(id: "codex", displayName: "Codex")
        let runtime = ScriptedRuntime(provider: codex, descriptors: [], snapshots: [quota(10)])
        // The default home now holds B; the pinned card still reads A from its own home.
        files.files["/Users/dev/.codex/auth.json"] = Fixtures.codexAuth(accountID: "ACCT-B", email: "b@test")
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex], descriptors: []), providers: [runtime],
            cache: cache, defaults: defaults,
            providerIdentityKeys: assembly.identityKeysByCard, currentIdentityKey: resolver
        )

        let outcome = await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), pinned.identity.key)
        // GUI relaunch and CLI read with the same assembly both keep the entry.
        let relaunch = WidgetDataStore(
            registry: WidgetRegistry(providers: [codex], descriptors: []), providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults, providerIdentityKeys: assembly.identityKeysByCard
        )
        XCTAssertNotNil(relaunch.localSnapshots["codex"])
        XCTAssertFalse(ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
            .hasStaleAccountStamp(providerID: "codex", currentIdentityKey: pinned.identity.key))
    }

    private func plainCodexStore(_ files: FakeFiles, defaults: UserDefaults, snapshots: [ProviderSnapshot])
        async -> (WidgetDataStore, ProviderSnapshotCache, ScriptedRuntime, ProviderAccountAssembly)
    {
        let assembly = await assemble(files, defaults: defaults)
        XCTAssertTrue(assembly.codexCards.isEmpty)
        XCTAssertEqual(assembly.cardsFollowingDefaultHome, ["codex"])
        let real = CodexProvider()
        let runtime = ScriptedRuntime(provider: real.provider, descriptors: real.widgetDescriptors, snapshots: snapshots)
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [real.provider], descriptors: real.widgetDescriptors),
            providers: [runtime], cache: cache, defaults: defaults,
            providerIdentityKeys: assembly.identityKeysByCard,
            currentIdentityKey: ProviderOwnerResolver.live(
                identityKeysByCard: assembly.identityKeysByCard,
                followsDefaultHome: assembly.cardsFollowingDefaultHome,
                observer: observer(files)
            )
        )
        return (store, cache, runtime, assembly)
    }

    /// A → B at the default home, then B's history scan misses: A's history must not be carried
    /// into B's snapshot, on screen or on disk.
    func testHistoryOfThePreviousAccountIsNotCarriedAfterAScanMiss() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles([
            "/Users/dev/.codex/auth.json": Fixtures.codexAuth(accountID: "ACCT-A", email: "a@test"),
        ])
        let (store, cache, _, _) = await plainCodexStore(
            files, defaults: defaults, snapshots: [quota(10, history: historyA), quota(70)]
        )

        _ = await store.refresh(providerID: "codex", force: true)
        XCTAssertEqual(store.localSnapshots["codex"]?.usageHistory, historyA)
        files.files["/Users/dev/.codex/auth.json"] = Fixtures.codexAuth(accountID: "ACCT-B", email: "b@test")
        _ = await store.refresh(providerID: "codex", force: true)

        XCTAssertNil(store.localSnapshots["codex"]?.usageHistory, "A's history must not ride with B's quota")
        XCTAssertNil(cache.loadSnapshots(providerIDs: ["codex"])["codex"]?.usageHistory)
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), "acct-b")
    }

    /// A → B, and B's first request fails: A's numbers must not stay on screen under B, and neither
    /// a GUI relaunch nor a CLI read as B may use A's cached entry.
    func testFailedRefreshAfterASwitchDoesNotKeepThePreviousAccountOnScreen() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles([
            "/Users/dev/.codex/auth.json": Fixtures.codexAuth(accountID: "ACCT-A", email: "a@test"),
        ])
        let failure = ProviderSnapshot.error(provider: CodexProvider().provider, message: "Codex is unavailable")
        let (store, cache, _, assembly) = await plainCodexStore(
            files, defaults: defaults, snapshots: [quota(10, history: historyA), failure]
        )

        _ = await store.refresh(providerID: "codex", force: true)
        files.files["/Users/dev/.codex/auth.json"] = Fixtures.codexAuth(accountID: "ACCT-B", email: "b@test")
        let outcome = await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.errorMessage(for: "codex"), "Codex is unavailable")
        XCTAssertNil(store.localSnapshots["codex"], "A's quota must not stay on screen as B's")
        XCTAssertEqual(cache.producedByIdentityKey(providerID: "codex"), assembly.identityKeysByCard["codex"])
        let relaunchAsB = await assemble(files, defaults: defaults)
        let relaunch = WidgetDataStore(
            registry: WidgetRegistry(providers: [CodexProvider().provider], descriptors: []), providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600),
            defaults: defaults, providerIdentityKeys: relaunchAsB.identityKeysByCard
        )
        XCTAssertNil(relaunch.localSnapshots["codex"])
        XCTAssertTrue(ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600)
            .hasStaleAccountStamp(providerID: "codex", currentIdentityKey: relaunchAsB.identityKeysByCard["codex"]))
    }

    /// Same account across a scan miss still keeps its last-good history.
    func testSameAccountStillKeepsItsHistoryAcrossAScanMiss() async throws {
        let defaults = makeScratchDefaults()
        let files = FakeFiles([
            "/Users/dev/.codex/auth.json": Fixtures.codexAuth(accountID: "ACCT-A", email: "a@test"),
        ])
        let (store, _, _, _) = await plainCodexStore(
            files, defaults: defaults, snapshots: [quota(10, history: historyA), quota(20)]
        )

        _ = await store.refresh(providerID: "codex", force: true)
        _ = await store.refresh(providerID: "codex", force: true)

        XCTAssertEqual(store.localSnapshots["codex"]?.usageHistory, historyA)
    }
}
