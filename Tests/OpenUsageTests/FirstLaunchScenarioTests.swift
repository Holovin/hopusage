import XCTest
@testable import OpenUsage

/// Three ways the first launch went wrong: a CLI run that left a cache behind before the app ever
/// opened, Skip after connecting a provider, and Skip on a welcome screen reopened after quitting.
@MainActor
final class FirstLaunchScenarioTests: XCTestCase {
    private func domain() -> (UserDefaults, String) {
        let name = "OpenUsageTests.FirstLaunchScenario.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return (defaults, name)
    }

    /// What `hopusage` writes to the app's domain on a run: the snapshot cache, the account registry,
    /// and Copilot's billing organization.
    private func writeCLIRun(_ defaults: UserDefaults) {
        ProviderSnapshotCache(userDefaults: defaults).store(ProviderSnapshot(
            providerID: "cursor", displayName: "Cursor", lines: [.text(label: "Plan", value: "Pro")], refreshedAt: Date()
        ))
        defaults.set(Data("{}".utf8), forKey: ProviderAccountsStore.storageKey)
        defaults.set("acme", forKey: "copilot.billingOrg")
    }

    func testACLICacheBeforeTheFirstAppLaunchIsStillAFreshInstall() {
        let (defaults, name) = domain()
        writeCLIRun(defaults)

        let fresh = SettingsMigrator.isFreshInstall(defaults: defaults, domainName: name)
        SettingsMigrator.migrate(defaults: defaults, domainName: name)
        if fresh { FirstLaunchSetup.markPending(defaults: defaults) }

        XCTAssertTrue(fresh, "a CLI cache is not an old install")
        XCTAssertNil(defaults.stringArray(forKey: "openusage.enabledProviders.v1"), "no legacy all-on provider list")
        XCTAssertTrue(FirstLaunchSetup.isPending(defaults: defaults), "the welcome screen opens")
    }

    func testTheCLIKeyListFollowsTheStoresItNames() {
        XCTAssertTrue(SettingsMigrator.isWrittenByCLI(ProviderAccountsStore.storageKey))
        let (defaults, name) = domain()
        writeCLIRun(defaults)
        let written = (defaults.persistentDomain(forName: name) ?? [:]).keys
        XCTAssertEqual(written.count, 3)
        XCTAssertTrue(written.allSatisfy(SettingsMigrator.isWrittenByCLI), "\(written.sorted())")
        XCTAssertFalse(SettingsMigrator.isWrittenByCLI("openusage.enabledProviders.v1"))
    }

    func testARealLegacyInstallWithACLICacheKeepsItsSettings() {
        let (defaults, name) = domain()
        writeCLIRun(defaults)
        defaults.set(["claude", "cursor"], forKey: "openusage.enabledProviders.v1")

        XCTAssertFalse(SettingsMigrator.isFreshInstall(defaults: defaults, domainName: name))
        SettingsMigrator.migrate(defaults: defaults, domainName: name)
        XCTAssertEqual(Set(defaults.stringArray(forKey: "openusage.enabledProviders.v1") ?? []), ["claude", "cursor"])
    }

    func testSkipAfterConnectingOpensAnEmptyDashboard() async {
        let (setup, enablement) = makeSetup(enabled: [])
        await setup.detect()
        await setup.connectSelected()
        XCTAssertEqual(enablement.enabledIDs, ["claude"], "precondition: connected")

        setup.skip()

        XCTAssertEqual(enablement.enabledIDs, [])
    }

    /// Quit mid-welcome with Claude connected, relaunch (the welcome reopens), then Skip.
    func testSkipOnAReopenedWelcomeOpensAnEmptyDashboard() async {
        let (setup, enablement) = makeSetup(enabled: ["claude"])
        await setup.detect()

        setup.skip()

        XCTAssertEqual(enablement.enabledIDs, [])
    }

    private final class Stub: ProviderRuntime {
        let provider = Provider(id: "claude", displayName: "Claude", icon: .providerMark("claude"))
        let widgetDescriptors: [WidgetDescriptor] = []
        func hasLocalCredentials() async -> Bool { true }
        func refresh() async -> ProviderSnapshot {
            ProviderSnapshot.make(provider: provider, plan: nil, lines: [], refreshedAt: Date())
        }
    }

    private func makeSetup(enabled: Set<String>) -> (FirstLaunchSetup, ProviderEnablementStore) {
        let (defaults, _) = domain()
        let enablement = ProviderEnablementStore(defaults: defaults)
        enablement.seedEnabledProviders(enabled)
        let card = Stub()
        let dataStore = WidgetDataStore(
            registry: WidgetRegistry(providers: [card.provider], descriptors: []),
            providers: [card], cache: ProviderSnapshotCache(userDefaults: defaults), defaults: defaults,
            isProviderEnabled: { enablement.isEnabled($0) }
        )
        let setup = FirstLaunchSetup(providers: [card.provider], cards: [card], enablement: enablement, dataStore: dataStore)
        return (setup, enablement)
    }
}
