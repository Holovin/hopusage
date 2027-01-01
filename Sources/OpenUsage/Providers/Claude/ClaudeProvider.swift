import Foundation

@MainActor
final class ClaudeProvider: CatalogProvider {
    static func makeProvider(id: String = "claude", displayName: String = "Claude") -> Provider {
        Provider(
            id: id,
            displayName: displayName,
            icon: .providerMark("claude"),
            links: [
                .init(label: "Status", url: "https://status.anthropic.com/"),
                .init(label: "Dashboard", url: "https://claude.ai/settings/usage")
            ]
        )
    }

    let provider: Provider
    let authStore: ClaudeAuthStore
    let usageClient: ClaudeUsageClient
    let logUsageScanner: ClaudeLogUsageScanner
    let piUsageScanner: PiUsageScanner
    let allowsUnattributedPiUsage: Bool
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing
    /// Fork: this account's Anthropic API billing (the API Usage row), read with its own Admin key.
    let apiUsage: ClaudeAPIUsage

    let liveState = LiveUsageState()
    var resetGrantsCheck: ClaudeResetGrantsCheck?
    /// Bumped by each claim, so a grants read that started before it can't cache pre-claim grants.
    var resetClaimEpoch = 0
    /// The last claim whose answer never arrived, kept so a retry of that grant reuses its request id.
    var unsettledResetClaim: (grantID: String, requestID: String)?

    init(
        provider: Provider = ClaudeProvider.makeProvider(),
        authStore: ClaudeAuthStore = ClaudeAuthStore(),
        usageClient: ClaudeUsageClient = ClaudeUsageClient(),
        logUsageScanner: ClaudeLogUsageScanner = ClaudeLogUsageScanner(),
        piUsageScanner: PiUsageScanner = .shared,
        allowsUnattributedPiUsage: Bool = true,
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { await ModelPricingStore.shared.current() },
        apiUsage: ClaudeAPIUsage? = nil
    ) {
        self.provider = provider
        self.authStore = authStore
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.piUsageScanner = piUsageScanner
        self.allowsUnattributedPiUsage = allowsUnattributedPiUsage
        self.now = now
        self.pricing = pricing
        // The app's catalog passes the card's real key store; any other construction (tests, previews)
        // gets an inert one that never reads a saved key or calls Anthropic.
        self.apiUsage = apiUsage ?? ClaudeAPIUsage.inert(cardID: provider.id)
    }

    static func descriptors(for provider: Provider) -> [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session", sessionStartSignal: .missingResetDate)
                .exportingLimit("session", unit: "percent"),
            // Fork: Fable is drawn inside the Weekly row (a second bar and reading), not as a row of
            // its own; plans without a Fable limit show Weekly alone.
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent")
                .withCompanion(
                    .percent(id: "\(provider.id).fable", provider: provider, title: "Fable")
                        .exportingLimit("fable", unit: "percent")
                ),
            .boundedDollars(id: "\(provider.id).extra", provider: provider, title: "Extra Usage", metricLabel: "Extra usage spent", limit: 100, valueWord: "spent")
                .exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars)),
            // Anthropic's one-off usage-limit reset grants (`cedar_ember`), shown read-only in the same
            // resets popover as Codex. Seeded On Demand and unpinned in `DefaultLayout`, like Codex's.
            .values(id: "\(provider.id).rateLimitResets", provider: provider, title: "Rate Limit Resets", metricLabel: "Rate Limit Resets", traySuffix: "resets", showsResetExpiries: true, hidesRowAtZero: true)
                .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available")),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: "From your Claude usage history (estimated)"
                )
        ] + WidgetDescriptor.spendTiles(provider: provider) + [
            // Fork: the account's Anthropic API spend, with the per-model breakdown on hover.
            .combined(id: "\(provider.id).apiUsage", provider: provider, title: ClaudeAPIUsageMapper.label,
                      isUsagePeriod: true)
        ]
    }

    func hasLocalCredentials() async -> Bool {
        // Never trigger another app's Keychain prompt during first-run detection. Encrypted Desktop
        // material still counts as a local login; the first manual refresh requests access if needed.
        let load = await loadOffMainActor { [authStore] in authStore.loadCredentialSet() }
        if load.candidates.contains(where: \.hasUsableAccessToken) { return true }
        return load.desktopStatus == .permissionRequired || load.desktopStatus == .stale
    }

    func refresh() async -> ProviderSnapshot {
        await refresh(
            credentialReloadsRemaining: 1,
            forceDesktopFallback: false,
            previousFallbackError: nil
        )
    }

    /// Claude Code can replace a login while a request is in flight. Reload once when that happens so
    /// the older account cannot reach the dashboard or cache; bound the retry for a changing source.
    private func refresh(
        credentialReloadsRemaining: Int,
        forceDesktopFallback: Bool,
        previousFallbackError: ClaudeAuthError?
    ) async -> ProviderSnapshot {
        let allowDesktopInteraction = ProviderRefreshContext.isManual
        let credentialLoad = await loadOffMainActor { [authStore] in
            authStore.loadCredentialSet(
                allowDesktopInteraction: allowDesktopInteraction,
                forceDesktopFallback: forceDesktopFallback
            )
        }
        let storedCandidates = credentialLoad.candidates
        let candidates = storedCandidates.filter {
            $0.hasUsableAccessToken && (!forceDesktopFallback || $0.source == .desktop)
        }
        if forceDesktopFallback {
            switch credentialLoad.desktopStatus {
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionRequired)
            case .stale, .invalid, .notFound:
                if let previousFallbackError {
                    return ProviderSnapshot.error(provider: provider, error: previousFallbackError)
                }
            case .notChecked, .available:
                break
            }
        }
        let hasLiveUsageCandidate = candidates.contains {
            authStore.liveUsageAvailability($0) == .available
        }
        let desktopFallbackWarning: String? = if !hasLiveUsageCandidate {
            switch credentialLoad.desktopStatus {
            case .permissionRequired:
                ClaudeAuthError.desktopPermissionRequired.localizedDescription
            case .stale:
                ClaudeAuthError.desktopTokenExpired.localizedDescription
            case .invalid:
                ClaudeAuthError.desktopCredentialsUnavailable.localizedDescription
            case .notChecked, .notFound, .available:
                nil
            }
        } else {
            nil
        }
        guard !candidates.isEmpty else {
            switch credentialLoad.desktopStatus {
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionRequired)
            case .stale:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopTokenExpired)
            case .invalid:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopCredentialsUnavailable)
            case .notChecked, .notFound, .available:
                break
            }
            AppLog.info(LogTag.auth("claude"), "no access token, not logged in")
            let error = ClaudeAuthError.notLoggedIn
            let snapshot = await snapshotWithLocalUsage(
                mapped: ClaudeMappedUsage(plan: nil, lines: []),
                warning: error.localizedDescription
            )
            guard let history = snapshot.usageHistory,
                  history.series.daily.contains(where: {
                      $0.totalTokens > 0 || ($0.costUSD ?? 0) > 0
                  })
            else {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
            return snapshot
        }

        // Per-source diagnostics at info level (token-free: source kind + refresh-token-present + expired
        // booleans) so a "token expired" report is diagnosable from a default log without a debug build —
        // e.g. all sources showing `refresh=no` explains why an expiry can never self-heal (issue #738).
        let sources = candidates.map { $0.diagnosticsLabel(now: now()) }.joined(separator: ", ")
        AppLog.info(LogTag.plugin("claude"), "refresh start (\(candidates.count) source\(candidates.count == 1 ? "" : "s"): \(sources))")
        let start = Date()
        // Probe each credential source in keychain-before-file order. An auth-expiry failure on one source (a
        // stale/locked-out token that an external `claude` re-login replaced in another source) falls
        // through to the next rather than failing the whole refresh; any non-auth error (rate limit,
        // request/transport failure) surfaces immediately so a real outage is never masked as a retry.
        var lastFallbackError: ClaudeAuthError?
        var credentialGeneration = ClaudeCredentialGeneration(storedCandidates)
        for state in candidates {
            // The environment token cannot read subscription usage. If a CLI login was rejected, try
            // Desktop before this spend-only fallback can turn the refresh into a false success.
            if !forceDesktopFallback,
               lastFallbackError != nil,
               credentialLoad.desktopStatus == .notChecked,
               authStore.liveUsageAvailability(state) == .inferenceOnlyToken
            {
                return await refresh(
                    credentialReloadsRemaining: credentialReloadsRemaining,
                    forceDesktopFallback: true,
                    previousFallbackError: lastFallbackError
                )
            }
            do {
                let snapshot = try await probe(
                    state: state,
                    credentialGeneration: &credentialGeneration,
                    fallbackWarning: desktopFallbackWarning
                )
                AppLog.info(LogTag.plugin("claude"), "refresh end (\(Int(Date().timeIntervalSince(start) * 1000))ms)")
                return snapshot
            } catch ClaudeAuthError.credentialsChanged where credentialReloadsRemaining > 0 {
                AppLog.info(LogTag.auth("claude"), "credential source changed during refresh; reloading current login")
                return await refresh(
                    credentialReloadsRemaining: credentialReloadsRemaining - 1,
                    forceDesktopFallback: forceDesktopFallback,
                    previousFallbackError: previousFallbackError
                )
            } catch let error as ClaudeAuthError where error.allowsAuthFallback {
                AppLog.warn(LogTag.auth("claude"), "\(state.source.label) failed (\(error)); falling back to next source if any")
                lastFallbackError = error
                continue
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }
        if !forceDesktopFallback,
           lastFallbackError != nil,
           credentialLoad.desktopStatus == .notChecked
        {
            AppLog.info(LogTag.auth("claude"), "stored Claude login failed; trying Claude Desktop")
            return await refresh(
                credentialReloadsRemaining: credentialReloadsRemaining,
                forceDesktopFallback: true,
                previousFallbackError: lastFallbackError
            )
        }
        return ProviderSnapshot.error(
            provider: provider,
            error: lastFallbackError ?? ClaudeAuthError.notLoggedIn
        )
    }

    private func probe(
        state initialState: ClaudeCredentialState,
        credentialGeneration: inout ClaudeCredentialGeneration,
        fallbackWarning: String?
    ) async throws -> ProviderSnapshot {
        var state = initialState
        var mapped = ClaudeMappedUsage(
            plan: ClaudeUsageMapper.formatPlan(
                subscriptionType: state.oauth.subscriptionType,
                rateLimitTier: state.oauth.rateLimitTier
            ),
            lines: []
        )

        var warning: String?
        switch authStore.liveUsageAvailability(state) {
        case .available:
            mapped = try await fetchLiveUsage(
                state: &state,
                credentialGeneration: &credentialGeneration
            )
            // A rate-limited fetch rides its "Updates blocked by Anthropic" notice on the mapped usage so
            // it reaches the header triangle even when the badge/note lines aren't in the user's layout.
            warning = mapped.warning
        case .missingProfileScope:
            // The login authenticates for inference but lacks the `user:profile` scope the usage endpoint
            // needs (typically a `claude setup-token` token). Don't leave the session/weekly bars silently
            // blank — log it for diagnosis and surface a provider header warning (the amber triangle, like
            // Z.ai's "no coding plan" notice) telling the user a re-login restores them. The local-log
            // spend tiles below are unaffected and still load.
            AppLog.warn(LogTag.plugin("claude"), "live usage unavailable: credential lacks the user:profile scope (inference-only token); re-login with `claude` to restore session/weekly limits")
            warning = ClaudeUsageMapper.missingProfileScopeWarning
        case .inferenceOnlyToken:
            // An explicit CLAUDE_CODE_OAUTH_TOKEN is inference-only by design; nothing to fetch and nothing
            // to nag about — the spend tiles still load below.
            break
        }
        if let fallbackWarning {
            warning = fallbackWarning
        }

        return await snapshotWithLocalUsage(mapped: mapped, warning: warning)
    }
}
