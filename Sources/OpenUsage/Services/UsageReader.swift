import Foundation

public struct UsageReadResult: Sendable {
    public let data: Data
    public let warnings: [String]
}

public enum UsageReaderError: LocalizedError, Sendable {
    case unknownProvider(String)
    case refreshFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownProvider(let providerID):
            "Unknown provider: \(providerID)"
        case .refreshFailed(let message):
            "Refresh failed: \(message)"
        }
    }
}

/// One-shot access to the same provider cache and refresh engine used by the menu-bar app.
/// It owns no timer, local server, status item, updater, or other long-lived app service.
@MainActor
public struct UsageReader {
    /// Reads which account is signed in for the given families (Claude, Codex). Reading Codex's
    /// identity can touch its Keychain secret, so only the families a request needs are passed.
    typealias AccountAssembler = @MainActor (_ families: Set<String>) async -> ProviderAccountAssembly

    private let defaults: UserDefaults
    private let providersOverride: [ProviderRuntime]?
    private let assembleAccounts: AccountAssembler?
    private let waitForShell: @MainActor () async -> Void

    public init(userDefaults: UserDefaults) {
        self.defaults = userDefaults
        self.providersOverride = nil
        self.assembleAccounts = nil
        self.waitForShell = { await LoginShellEnvironment.shared.waitForCapture() }
    }

    init(
        userDefaults: UserDefaults, providers: [ProviderRuntime], assembleAccounts: AccountAssembler? = nil,
        waitForShell: @escaping @MainActor () async -> Void = {}
    ) {
        self.defaults = userDefaults
        self.providersOverride = providers
        self.assembleAccounts = assembleAccounts
        self.waitForShell = waitForShell
    }

    public func read(providerID requestedProviderID: String? = nil, force: Bool = false) async throws -> UsageReadResult {
        // Only the families the request names: `hopusage cursor` reads no Claude or Codex login, and
        // an unknown id fails without one. A full read (no id) still observes every family.
        let accountFamilies: Set<String> = requestedProviderID.map { id in
            let family = ProviderAccountID.family(of: id.lowercased())
            return ProviderAccountID.families.contains(family) ? [family] : []
        } ?? ProviderAccountID.families
        // The first launch may have no saved shell exports. Identity and usage must see the same
        // CLAUDE_CONFIG_DIR / CODEX_HOME, even when the answer comes entirely from the disk cache.
        if !accountFamilies.isEmpty { await waitForShell() }
        let accountAssembly: ProviderAccountAssembly
        if let assembleAccounts {
            accountAssembly = await assembleAccounts(accountFamilies)
        } else if providersOverride == nil, !accountFamilies.isEmpty {
            accountAssembly = await ProviderAccountAssembly.make(
                defaults: defaults, waitsForLoginShell: false, families: accountFamilies
            )
        } else {
            accountAssembly = ProviderAccountAssembly(identityKeysByCard: [:])
        }
        let enablement = ProviderEnablementStore(defaults: defaults)
        let requestedToken = requestedProviderID?.lowercased()
        // Explicit reads include disabled cards. Only build descriptors here. The refresh engine resolves runtimes on a cache miss.
        let includesProvider: @MainActor (String) -> Bool = { id in
            guard let token = requestedToken else { return enablement.isEnabled(id) }
            return id == token || ProviderAccountID.family(of: id) == token
        }
        let providers = providersOverride?.filter { includesProvider($0.provider.id) } ?? ProviderCatalog.registrations(
            defaults: defaults,
            claudeCards: accountAssembly.claudeCards,
            codex: accountAssembly.codex,
            claudeIdentityKeys: accountAssembly.identityKeysByCard,
            including: includesProvider
        )
        if let requestedToken, providers.isEmpty {
            throw UsageReaderError.unknownProvider(requestedToken)
        }
        let registry = WidgetRegistry.from(providers)
        let knownIDs = Set(registry.providers.map(\.id))
        let cache = ProviderSnapshotCache(
            userDefaults: defaults, allowsPersistedFreshness: true,
            lockURL: ProviderSnapshotCache.sharedLockURL
        )
        let allProviderIDs = registry.providers.map(\.id)
        // The same account guard the app applies at launch: an entry that provably belongs to another
        // account (swap since it was written) is never served, and its provider counts as needing a
        // refresh even while the stale entry is TTL-fresh.
        let staleAccountStampIDs = Set(allProviderIDs.filter {
            cache.hasStaleAccountStamp(providerID: $0, currentIdentityKey: accountAssembly.identityKeysByCard[$0])
        })
        let cachedSnapshots = cache.loadSnapshots(providerIDs: allProviderIDs)
            .filter { providerID, _ in !staleAccountStampIDs.contains(providerID) }
        let savedOrder = LayoutPersistence(
            defaults: defaults,
            storageKey: "openusage.layout.v1"
        ).loadProviderOrder() ?? []
        let enabledOrderedIDs = registry.orderedProviderIDs(savedOrder: savedOrder)
        let needsRefresh = force || enabledOrderedIDs.contains {
            cache.snapshot(providerID: $0) == nil || staleAccountStampIDs.contains($0)
        }
        var snapshots = cachedSnapshots
        var warnings: [String] = []
        var errors: [String: String] = [:]

        if needsRefresh {
            if accountFamilies.isEmpty { await waitForShell() }
            let dataStore = WidgetDataStore(
                registry: registry,
                providers: providers,
                cache: cache,
                defaults: defaults,
                isProviderEnabled: includesProvider,
                // The CLI shares the app's snapshot cache, so its writes must carry the same account
                // stamp — an unstamped claude/codex entry would be discarded at the app's next launch.
                providerIdentityKeys: accountAssembly.identityKeysByCard,
                currentIdentityKey: ProviderOwnerResolver.live(
                    identityKeysByCard: accountAssembly.identityKeysByCard,
                    followsDefaultHome: accountAssembly.cardsFollowingDefaultHome
                )
            )
            let pending = PendingJSONLWrites()
            await PendingJSONLWrites.$current.withValue(pending) {
                await dataStore.refreshAll(force: force)
            }
            await pending.flush()
            // A card can finish before another provider or a cache drain suspends this CLI read.
            snapshots = dataStore.snapshots.filter { id, _ in
                dataStore.localSnapshotRevisions[id] == cache.settingsRevision(for: id)
            }
            errors = dataStore.providerErrors
            warnings = enabledOrderedIDs
                .compactMap { id in errors[id].map { "\(id): \($0)" } }
        }

        let state = LocalUsageAPI.State(
            enabledOrderedIDs: enabledOrderedIDs,
            knownIDs: knownIDs,
            snapshots: snapshots,
            limitDescriptors: registry.limitDescriptorsByProvider,
            errors: errors
        )
        let path = requestedToken.map { "/v1/limits/\($0)" } ?? "/v1/limits"
        let response = LocalUsageAPI.respond(method: "GET", path: path, state: state)
        guard let data = response.body else {
            // Unreachable in practice: the token was validated above and the limits routes always
            // produce a body for a known token. Fail loudly rather than print nothing.
            throw UsageReaderError.refreshFailed(warnings.first ?? "local read produced no data")
        }
        return UsageReadResult(data: data, warnings: warnings)
    }

}
