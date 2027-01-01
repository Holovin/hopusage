import XCTest
@testable import OpenUsage

/// `hopusage cursor` must not read another family's login: Codex's identity read can open its
/// Keychain item and wait on a permission dialog the user never asked for.
@MainActor
final class UsageReaderTargetedReadTests: XCTestCase {
    private final class Stub: CatalogProvider {
        let provider: Provider
        private let descriptors: [WidgetDescriptor]
        var descriptorReads = 0
        var widgetDescriptors: [WidgetDescriptor] {
            descriptorReads += 1
            return descriptors
        }
        var launchSnapshots: [ProviderSnapshot] = []
        func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot) { launchSnapshots.append(snapshot) }

        var refreshCount = 0
        var probe: ConcurrentRequestProbe?

        static func card(_ id: String) -> Provider {
            Provider(id: id, displayName: id, icon: .providerMark(ProviderAccountID.family(of: id)))
        }

        init(_ id: String) {
            provider = Self.card(id)
            descriptors = Self.descriptors(for: provider)
        }

        static func descriptors(for provider: Provider) -> [WidgetDescriptor] {
            [WidgetDescriptor.percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent")]
        }

        func hasLocalCredentials() async -> Bool { true }

        func refresh() async -> ProviderSnapshot {
            refreshCount += 1
            await probe?.enter()
            return ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName,
                lines: [.progress(label: "Weekly", used: 20, limit: 100, format: .percent)], refreshedAt: Date()
            )
        }
    }

    private func defaults() -> UserDefaults {
        let suite = "UsageReaderTargetedReadTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private let codexCards = ["codex": "codex-key-a", "codex@b2": "codex-key-b"]

    func testCatalogSelectsOnlyTheRequestedProvidersAndPreservesCanonicalOrder() {
        let defaults = defaults()
        let targeted = ProviderCatalog.make(defaults: defaults) { ["cursor", "copilot-cli"].contains($0) }
        XCTAssertEqual(targeted.map(\.provider.id), ["copilot-cli", "cursor"])
        XCTAssertTrue(ProviderCatalog.make(defaults: defaults, including: { _ in false }).isEmpty)
    }

    func testInstalledCatalogMetadataMatchesTheAppWithoutResolvingARuntime() {
        let defaults = defaults()
        let registrations = ProviderCatalog.registrations(defaults: defaults)
        let lazyRegistry = WidgetRegistry.from(registrations)
        XCTAssertTrue(registrations.allSatisfy { $0.loaded == nil })
        let app = WidgetRegistry.from(ProviderCatalog.make(defaults: defaults))
        XCTAssertEqual(lazyRegistry.providers, app.providers)
        XCTAssertEqual(lazyRegistry.descriptors, app.descriptors)
        XCTAssertEqual(lazyRegistry.limitDescriptorsByProvider, app.limitDescriptorsByProvider)
        XCTAssertEqual(lazyRegistry.historyDescriptorsByProvider, app.historyDescriptorsByProvider)
    }

    func testOnlyCacheMissesAndForcedCardsResolveRuntimes() async throws {
        let defaults = defaults()
        ProviderEnablementStore(defaults: defaults).seedEnabledProviders(["cursor", "grok"])
        var built: [String] = []
        let cards = ["cursor", "grok", "devin"].map { id in
            ProviderRegistration(Stub.card(id)) { provider in
                built.append(provider.id)
                return Stub(provider.id)
            }
        }
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.store(await Stub("cursor").refresh())
        let reader = UsageReader(userDefaults: defaults, providers: cards)
        let hit = try await reader.read(providerID: "cursor")
        XCTAssertTrue(String(decoding: hit.data, as: UTF8.self).contains("weekly"))
        XCTAssertEqual(built, [])
        _ = try await reader.read()
        XCTAssertEqual(built, ["grok"], "The other enabled card is still fresh")
        _ = try await reader.read(providerID: "cursor", force: true)
        XCTAssertEqual(built, ["grok", "cursor"])
        XCTAssertNil(cards[2].loaded)
    }

    func testMatchingAccountLaunchSnapshotIsAdoptedOnceOnFirstUse() async throws {
        let defaults = defaults()
        for id in ["codex", "claude"] {
            let card = ProviderRegistration(Stub.card(id)) { Stub($0.id) }
            let snapshot = await Stub(id).refresh()
            let cache = ProviderSnapshotCache(userDefaults: defaults)
            cache.store(snapshot, producedByIdentityKey: "owner")
            let store = WidgetDataStore(registry: .from([card]), providers: [card], cache: cache,
                                        defaults: defaults, providerIdentityKeys: [id: "owner"])
            XCTAssertNil(card.loaded)
            _ = await store.refresh(providerID: id, force: true)
            _ = await store.refresh(providerID: id, force: true)
            let live = try XCTUnwrap(card.loaded as? Stub)
            XCTAssertEqual(live.launchSnapshots, [snapshot])
            XCTAssertEqual(live.refreshCount, 2)
        }
    }

    func testCachedExplicitReadDoesNotBuildAnotherProvidersDescriptors() async throws {
        let defaults = defaults()
        let selected = Stub("cursor")
        let unrelated = Stub("grok")
        let snapshot = await selected.refresh()
        ProviderSnapshotCache(userDefaults: defaults).store(snapshot)
        let reader = UsageReader(userDefaults: defaults, providers: [selected, unrelated])
        let result = try await reader.read(providerID: "CURSOR")
        XCTAssertFalse(result.data.isEmpty)
        XCTAssertEqual(selected.refreshCount, 1)
        XCTAssertEqual(selected.descriptorReads, 1)
        XCTAssertEqual(unrelated.descriptorReads, 0)
    }

    func testShellCaptureOnlyPrecedesAnIdentityReadOrAnActualFetch() async throws {
        let defaults = defaults()
        let cursor = Stub("cursor")
        var calls: [String] = []
        let reader = UsageReader(userDefaults: defaults, providers: [cursor, Stub("codex")], assembleAccounts: { families in
            if !families.isEmpty { calls.append("account") }
            return ProviderAccountAssembly(identityKeysByCard: [:])
        }, waitForShell: { calls.append("shell") })
        _ = try await reader.read(providerID: "cursor")
        XCTAssertEqual(calls, ["shell"])
        calls.removeAll()
        let start = ContinuousClock.now
        _ = try await reader.read(providerID: "cursor")
        print("CLI cached Cursor read \(start.duration(to: .now))")
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(cursor.refreshCount, 1)
        _ = try await reader.read(providerID: "codex")
        XCTAssertEqual(calls, ["shell", "account"])
        calls.removeAll()
        _ = try await reader.read(providerID: "cursor", force: true)
        XCTAssertEqual(calls, ["shell"])
    }

    private func reader(_ defaults: UserDefaults, _ providers: [Stub], families: @escaping (Set<String>) -> Void) -> UsageReader {
        let keys = codexCards
        return UsageReader(userDefaults: defaults, providers: providers, assembleAccounts: { requested in
            families(requested)
            return ProviderAccountAssembly(identityKeysByCard: keys.filter { requested.contains(ProviderAccountID.family(of: $0.key)) })
        })
    }

    func testFreshCursorReadObservesNoAccountFamily() async throws {
        let defaults = defaults()
        let cursor = Stub("cursor")
        ProviderSnapshotCache(userDefaults: defaults).store(await cursor.refresh())
        cursor.refreshCount = 0
        var observed: [Set<String>] = []

        _ = try await reader(defaults, [cursor, Stub("codex")], families: { observed.append($0) }).read(providerID: "cursor")

        XCTAssertEqual(observed, [[]], "no Claude or Codex identity read for a Cursor request")
        XCTAssertEqual(cursor.refreshCount, 0, "the fresh cache answers")
    }

    func testUnknownProviderFailsWithoutObservingAccounts() async {
        var observed: [Set<String>] = []
        do {
            _ = try await reader(defaults(), [Stub("cursor"), Stub("codex")], families: { observed.append($0) })
                .read(providerID: "nope")
            XCTFail("expected unknownProvider")
        } catch UsageReaderError.unknownProvider(let id) {
            XCTAssertEqual(id, "nope")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(observed, [[]])
    }

    func testCodexFamilyRequestObservesOnlyCodexAndRefreshesEveryCodexCard() async throws {
        let codexA = Stub("codex")
        let codexB = Stub("codex@b2")
        let probe = ConcurrentRequestProbe(expected: 2)
        codexA.probe = probe
        codexB.probe = probe
        var observed: [Set<String>] = []

        _ = try await reader(defaults(), [Stub("cursor"), codexA, codexB], families: { observed.append($0) })
            .read(providerID: "codex")

        XCTAssertEqual(observed, [["codex"]])
        XCTAssertEqual(codexA.refreshCount, 1)
        XCTAssertEqual(codexB.refreshCount, 1)
        let peak = await probe.peak
        XCTAssertEqual(peak, 2)
    }

    func testFullReadStillObservesEveryFamily() async throws {
        var observed: [Set<String>] = []
        _ = try await reader(defaults(), [Stub("cursor")], families: { observed.append($0) }).read()
        XCTAssertEqual(observed, [ProviderAccountID.families])
    }
}
