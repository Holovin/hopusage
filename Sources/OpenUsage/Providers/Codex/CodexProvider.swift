import Foundation

@MainActor
final class CodexProvider: CatalogProvider {
    static func makeProvider(id: String = "codex", displayName: String = "Codex") -> Provider {
        Provider(id: id, displayName: displayName, icon: .providerMark("codex"), links: [
            .init(label: "Status", url: "https://status.openai.com/"),
            .init(label: "Dashboard", url: "https://chatgpt.com/settings/usage")
        ])
    }

    let provider: Provider
    let historyScope: CodexHistoryScope

    private let localHistory = CodexHistoryRefresh<CodexLocalHistory, CodexHistoryKey>()
    let localHistoryWait: Duration

    let authStore: CodexAuthStore
    let usageClient: CodexUsageClient
    let logUsageScanner: CodexLogUsageScanner
    let piUsageScanner: PiUsageScanner
    let openCodeUsageScanner: OpenCodeCodexUsageScanner
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing
    let fallbackModel: @MainActor () -> String?
    /// Fork: this account's OpenAI API billing (the API Usage row), read with its own Admin key.
    let apiUsage: OpenAIAPIUsage

    init(
        localHistoryWait: Duration = .seconds(5),
        provider: Provider = CodexProvider.makeProvider(),
        authStore: CodexAuthStore = CodexAuthStore(),
        usageClient: CodexUsageClient = CodexUsageClient(),
        logUsageScanner: CodexLogUsageScanner = CodexLogUsageScanner(),
        piUsageScanner: PiUsageScanner = .shared,
        openCodeUsageScanner: OpenCodeCodexUsageScanner = OpenCodeCodexUsageScanner(),
        historyScope: CodexHistoryScope = .allHomes,
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { await ModelPricingStore.shared.current() },
        fallbackModel: @escaping @MainActor () -> String? = { CodexFallbackModelSetting.current() },
        apiUsage: OpenAIAPIUsage? = nil
    ) {
        self.localHistoryWait = localHistoryWait
        self.provider = provider
        self.historyScope = historyScope
        self.authStore = authStore
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.piUsageScanner = piUsageScanner
        self.openCodeUsageScanner = openCodeUsageScanner
        self.now = now
        self.pricing = pricing
        self.fallbackModel = fallbackModel
        // The app's catalog passes the card's real key store; any other construction (tests, previews)
        // gets an inert one that never reads a saved key or calls OpenAI.
        self.apiUsage = apiUsage ?? OpenAIAPIUsage.inert(cardID: provider.id)
    }

    static func descriptors(for provider: Provider) -> [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session", hidesResetAtZero: true)
                .exportingLimit("session", unit: "percent"),
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly", hidesResetAtZero: true)
                .exportingLimit("weekly", unit: "percent"),
            // Fork: the model-specific Spark limits (GPT-5.3-Codex-Spark) are no longer shown.
            .combined(id: "\(provider.id).credits", provider: provider, title: "Extra Usage", metricLabel: "Credits", hidesRowAtZero: true)
                .exportingLimit("credits", kind: .balance, unit: "credits", source: .value(kind: .count, label: "credits"))
                .exportingLimit("creditValue", kind: .balance, unit: "usd", source: .value(kind: .dollars)),
            .values(id: "\(provider.id).rateLimitResets", provider: provider, title: "Rate Limit Resets", metricLabel: "Rate Limit Resets", traySuffix: "resets", showsResetExpiries: true, hidesRowAtZero: true)
                .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available")),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: "From your Codex logs (estimated)"
                )
        ] + WidgetDescriptor.spendTiles(provider: provider) + [
            // Fork: the account's OpenAI API spend, with the per-project breakdown on hover.
            .combined(id: "\(provider.id).apiUsage", provider: provider, title: OpenAIAPIUsageMapper.label,
                      isUsagePeriod: true)
        ]
    }

    func hasLocalCredentials() async -> Bool {
        // Same sources as `refresh()`: auth.json candidates first, keychain as the fallback. Only a
        // usable access token counts (see `hasUsableAccessToken`) — an API-key-only auth.json can't
        // serve the usage API, so seeding it on would just show an error row.
        await loadOffMainActor { [authStore] in
            if authStore.loadAuthCandidates().contains(where: \.hasUsableAccessToken) { return true }
            if let keychain = authStore.loadKeychainAuth() { return keychain.hasUsableAccessToken }
            // A Keychain login macOS hasn't let OpenUsage read yet is still a login on this Mac. An account
            // card can't tell whose login it is without reading it.
            guard authStore.expectedIdentity == nil else { return false }
            return authStore.keychain.genericPasswordExists(service: CodexAuthStore.keychainService) == true
        }
    }

    func refresh() async -> ProviderSnapshot {
        if authStore.expectedIdentity != nil { return await refreshAccount() }
        let fileCandidates = await loadOffMainActor { [authStore] in authStore.loadAuthCandidates() }
        var lastFallbackError: Error?

        for candidate in fileCandidates {
            var state = candidate
            do {
                return try await probe(authState: &state)
            } catch let error as CodexAuthError where error.allowsAuthFallback {
                lastFallbackError = error
                continue
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }

        if var keychainCandidate = await loadOffMainActor({ [authStore] in authStore.loadKeychainAuth() }) {
            do {
                return try await probe(authState: &keychainCandidate)
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }

        if let lastFallbackError {
            return ProviderSnapshot.error(provider: provider, error: lastFallbackError)
        }
        return ProviderSnapshot.error(provider: provider, error: CodexAuthError.notLoggedIn)
    }

    /// Fetches usage for one credential, refreshing and persisting its token when it may. On return
    /// `authState` holds the credential as last written, so callers can check it is still current.
    func probe(authState: inout CodexAuthState) async throws -> ProviderSnapshot {
        var onDisk = authState
        return try await probe(authState: &authState, onDisk: &onDisk)
    }

    /// `authState` is the working credential; `onDisk` is what its source held when we last read or
    /// wrote it. They differ once a rotated token could not be written back: the fresh token keeps
    /// serving this refresh while conflict checks still compare against the source.
    func probe(authState: inout CodexAuthState, onDisk: inout CodexAuthState) async throws -> ProviderSnapshot {
        guard var accessToken = authState.auth.tokens?.accessToken, !accessToken.isEmpty else {
            if authState.auth.apiKey?.isEmpty == false {
                throw CodexAuthError.usageAPIKey
            }
            throw CodexAuthError.notLoggedIn
        }

        if authStore.needsRefresh(authState.auth) {
            // The `codex` CLI may have rotated the token on disk since we loaded it. Re-read the live
            // credential first and adopt its (newer) access token — refreshing our stale copy would send
            // an already-rotated refresh_token and trip `refresh_token_reused` (issue #516).
            if let live = await authStore.reload(authState.source),
               let liveToken = live.auth.tokens?.accessToken, !liveToken.isEmpty {
                authState = live
                onDisk = live
                accessToken = liveToken
            }
        }

        if authStore.needsRefresh(authState.auth),
           let refreshToken = authState.auth.tokens?.refreshToken,
           !refreshToken.isEmpty {
            let refreshed = try await refreshAccessToken(authState: &authState, onDisk: &onDisk, refreshToken: refreshToken)
            accessToken = refreshed
        }

        let response = try await fetchUsageWithRetry(accessToken: accessToken, authState: &authState, onDisk: &onDisk)
        // The access token may have rotated during the usage fetch's refresh-and-retry; read the live one.
        let currentToken = authState.auth.tokens?.accessToken ?? accessToken
        let resetCredits = await fetchResetCreditsBestEffort(
            accessToken: currentToken,
            accountID: authState.auth.tokens?.accountID
        )
        let mapped = try CodexUsageMapper.mapUsageResponse(response, resetCredits: resetCredits, now: now())

        // An opaque login may not carry either an account ID or an email. In that case a token
        // change invalidates the pending scan conservatively. Only the fingerprint leaves this scope.
        let login = CodexAccountIdentity(auth: authState.auth)?.key ?? authStore.expectedIdentity?.key ?? currentToken
        return await snapshot(mapped: mapped, login: login)
    }

    func snapshot(mapped initial: CodexMappedUsage, login: String? = nil) async -> ProviderSnapshot {
        var mapped = initial
        let deadline = ContinuousClock.now.advanced(by: localHistoryWait)
        let selectedFallbackModel = fallbackModel()
        let fingerprint = CodexHistoryKey.fingerprint(login ?? authStore.expectedIdentity?.key ?? provider.id)
        let (claims, ready) = await historyClaims()
        // A feed can withdraw or reprice the selected model without changing its name.
        // Resolve only selected references here. Use the same catalog for the key and all sources.
        let catalog: ModelPricing?
        if ready, selectedFallbackModel != nil {
            let inputDeadline = localHistoryWait > .zero ? deadline : .now.advanced(by: .seconds(5))
            catalog = await ProviderRefreshDeadline.value(until: inputDeadline) { [pricing] in await pricing() }
        } else {
            catalog = nil
        }
        let fallbackPricing: UsageHistoryContext.FallbackPricing? = selectedFallbackModel.flatMap { model in
            catalog.map { pricing in
                pricing.fallbackRates(model: model, providerID: "codex").map { .available($0) } ?? .unavailable
            }
        }
        let key = CodexHistoryKey(login: fingerprint, fallbackModel: selectedFallbackModel,
                                  claimsPiUsage: historyScope.claimsPiUsage, claims: claims,
                                  fallbackPricing: fallbackPricing)
        let needsOwnerCheck: Bool
        if case .account = historyScope { needsOwnerCheck = !claims.logHomes.read.isEmpty }
        else { needsOwnerCheck = false }
        var history: CodexLocalHistory?
        if ready, selectedFallbackModel == nil || catalog != nil {
            let piCardID = ProviderAccountID.family(of: provider.id)
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            let reserve = needsOwnerCheck ? min(remaining / 10, .milliseconds(250)) : .zero
            history = await localHistory.value(wait: remaining - reserve, key: key) {
                [pricing, logUsageScanner, piUsageScanner, openCodeUsageScanner, now] in
                let effective: ModelPricing
                if let catalog { effective = catalog } else { effective = await pricing() }
                return await Self.scanLocalHistory(
                    claims: key.claims, claimsPiUsage: key.claimsPiUsage, piCardID: piCardID,
                    pricing: effective, fallbackModel: key.fallbackModel, logUsageScanner: logUsageScanner,
                    piUsageScanner: piUsageScanner, openCodeUsageScanner: openCodeUsageScanner, now: now
                )
            }
        }
        // Billing can suspend while a secondary home changes owners. Verify immediately before
        // publication, even for a pending scan whose context would allow carrying an older total.
        // Charge only local work to the history budget. The provider deadline covers billing too.
        let checkBudget = localHistoryWait > .zero ? max(.zero, ContinuousClock.now.duration(to: deadline)) : .seconds(5)
        let api = await apiUsage.current()
        var publishedKey = key
        if needsOwnerCheck, case let .account(identity, homes, _) = historyScope {
            let checked = await ProviderRefreshDeadline.value(within: checkBudget) { [authStore] in
                await loadOffMainActor { homes.recheck(claims, for: identity, authStore: authStore) }
            }
            if checked != claims {
                history = nil
                publishedKey.claims = checked ?? homes.unresolvedClaims
                AppLog.info(LogTag.plugin("codex"), "history ownership changed or could not be verified")
            }
        }
        if let history, let usage = history.usageHistory {
            // A retained scan may be collected on a later day; project Today/Yesterday at collection.
            SpendTileMapper.appendHistory(usage, to: &mapped.lines, now: now(), note: history.sourceNote)
        }
        let warning = history == nil ? "Local token history is still updating." : nil
        if warning != nil {
            AppLog.warn(LogTag.plugin("codex"), "local history scan deferred; publishing live quota")
        }
        // Pending history is not evidence of no usage. The store may restore last-good spend rows.
        if history != nil { MetricLine.appendNoDataIfNeeded(&mapped.lines) }
        if let line = api.line { mapped.lines.append(line) }
        let warnings = [warning, api.warning].compactMap { $0 }
        var snapshot = ProviderSnapshot.make(
            provider: provider, plan: mapped.plan, lines: mapped.lines, refreshedAt: now(),
            usageHistory: history?.usageHistory, warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")
        )
        let resetNames = CodexUsageMapper.resetNames(in: mapped.lines)
        snapshot.resetNames = resetNames.isEmpty ? nil : resetNames
        snapshot.historyContext = publishedKey.context
        return snapshot
    }

    private struct CodexLocalHistory: Sendable {
        var sourceNote: String
        var usageHistory: ProviderUsageHistory?
    }

    private func historyClaims() async -> (claims: CodexHistoryClaims, ready: Bool) {
        switch historyScope {
        case .allHomes:
            return (CodexHistoryClaims(logHomes: logUsageScanner.allHomes(), ownsDefaultLogin: true), true)
        case let .account(identity, homes, _):
            // Revalidate the homes before collecting even a completed scan. Ownership and the scan
            // share the normal five-second budget. A zero scan wait still resolves the login.
            let budget = localHistoryWait > .zero ? localHistoryWait : .seconds(5)
            let claims = await ProviderRefreshDeadline.value(within: budget) { [authStore] in
                await homes.currentClaims(for: identity, authStore: authStore)
            }
            return (claims ?? homes.unresolvedClaims, claims != nil)
        }
    }

    private static func scanLocalHistory(
        claims: CodexHistoryClaims,
        claimsPiUsage: Bool,
        piCardID: String,
        pricing: ModelPricing,
        fallbackModel selectedFallbackModel: String?,
        logUsageScanner: CodexLogUsageScanner,
        piUsageScanner: PiUsageScanner,
        openCodeUsageScanner: OpenCodeCodexUsageScanner,
        now: @Sendable () -> Date
    ) async -> CodexLocalHistory {
        let scanDate = now()
        // Three independent local sources: reading rollout files, pi's JSONL, and OpenCode's SQLite
        // concurrently keeps the slowest one — not their sum — on the background scan's path.
        async let native = logUsageScanner.scan(
            homes: claims.logHomes, now: scanDate, pricing: pricing, fallbackModel: selectedFallbackModel
        )
        // The Fallback Model is a card setting: pi and OpenCode estimate unknown models with it too.
        async let pi = claimsPiUsage ? piUsageScanner.scan(
            cardID: piCardID, now: scanDate, pricing: pricing, fallbackModel: selectedFallbackModel
        ) : nil
        async let openCode = claims.ownsDefaultLogin
            ? openCodeUsageScanner.scan(now: scanDate, pricing: pricing, fallbackModel: selectedFallbackModel) : nil
        let (nativeScan, piScan, openCodeScan) = await (native, pi, openCode)
        let baseNote = Self.localUsageSourceNote(hasPi: piScan != nil, hasOpenCode: openCodeScan != nil)
        var usageHistory: ProviderUsageHistory?
        // Cancellation must not publish a partial combined history.
        if !Task.isCancelled {
            if let scan = DailyUsageAccumulator.merged([nativeScan, piScan, openCodeScan]) {
                usageHistory = scan
            } else if claims.ownsNoHome && !claimsPiUsage {
                // A card left with no source must clear, or the store keeps showing spend that moved
                // to another card. An owned source that came back empty may have failed to read, so it
                // keeps the last-good history instead.
                usageHistory = ProviderUsageHistory(series: DailyUsageSeries(daily: []))
            }
        }

        AppLog.info(LogTag.plugin("codex"), "local history scan completed")
        return CodexLocalHistory(sourceNote: baseNote, usageHistory: usageHistory)
    }

    private static func localUsageSourceNote(hasPi: Bool, hasOpenCode: Bool) -> String {
        var sources = ["Codex logs"]
        if hasPi { sources.append("pi") }
        if hasOpenCode { sources.append("OpenCode") }
        let joined = sources.count > 2
            ? sources.dropLast().joined(separator: ", ") + ", and " + sources[sources.count - 1]
            : sources.joined(separator: " and ")
        return "From your \(joined) (estimated)"
    }

    /// Fetches the on-demand reset-credit balance (and per-credit expiry) without ever failing the
    /// refresh: this is supplementary to the usage metrics, so a network error, timeout, or non-2xx just
    /// yields `nil` and the mapper falls back to the count embedded in the usage body. Logged, not thrown —
    /// the user still gets Session/Weekly/Credits even if this endpoint is down.
    private func fetchResetCreditsBestEffort(accessToken: String, accountID: String?) async -> HTTPResponse? {
        do {
            return try await usageClient.fetchResetCredits(accessToken: accessToken, accountID: accountID)
        } catch {
            AppLog.warn(LogTag.plugin("codex"), "reset-credit fetch failed; using usage-body count: \(error.localizedDescription)")
            return nil
        }
    }

    private func fetchUsageWithRetry(
        accessToken: String, authState: inout CodexAuthState, onDisk: inout CodexAuthState
    ) async throws -> HTTPResponse {
        var working = authState
        var baseline = onDisk
        defer {
            authState = working
            onDisk = baseline
        }
        return try await ProviderAuthRetry.fetch(
            token: accessToken,
            attempt: { try await self.usageClient.fetchUsage(accessToken: $0, accountID: working.auth.tokens?.accountID) },
            refreshAccessToken: {
                guard let refreshToken = working.auth.tokens?.refreshToken, !refreshToken.isEmpty else {
                    throw CodexAuthError.tokenExpired
                }
                do {
                    return try await self.refreshAccessToken(authState: &working, onDisk: &baseline, refreshToken: refreshToken)
                } catch let error as CodexAuthError {
                    throw error
                } catch {
                    throw CodexUsageError.connectionFailed
                }
            },
            connectionFailed: CodexUsageError.connectionFailed,
            authExpired: CodexAuthError.tokenExpired
        )
    }

    private func refreshAccessToken(
        authState: inout CodexAuthState, onDisk: inout CodexAuthState, refreshToken: String
    ) async throws -> String {
        let response = try await usageClient.refreshToken(refreshToken)
        // A login that changed while our request was in flight is newer than ours; never write over it.
        guard await authStore.reload(authState.source) == onDisk else {
            AppLog.warn(LogTag.auth("codex"), "login changed while refreshing the token; keeping the login on disk")
            throw CodexAuthError.tokenConflict
        }
        var rotated = authState
        rotated.auth.tokens?.accessToken = response.accessToken
        if let refreshToken = response.refreshToken {
            rotated.auth.tokens?.refreshToken = refreshToken
        }
        if let idToken = response.idToken {
            rotated.auth.tokens?.idToken = idToken
        }
        rotated.auth.lastRefresh = OpenUsageISO8601.string(from: now())
        // Fail loudly: a swallowed save strands the rotated token on disk (next launch re-refreshes /
        // can surface a false "token expired"). The refreshed token works for this session, so log and
        // continue. This is also the only call site of authStore.save, so a genuinely undecodable
        // payload (CodexAuthError.invalidAuthPayload) now surfaces in the log instead of vanishing.
        do {
            let replacing = onDisk
            try await loadOffMainActor { [authStore, rotated, replacing] in
                try authStore.save(rotated, replacing: replacing)
            }
            onDisk = rotated
        } catch CodexAuthError.tokenConflict {
            AppLog.warn(LogTag.auth("codex"), "login changed while refreshing the token; keeping the login on disk")
            throw CodexAuthError.tokenConflict
        } catch {
            AppLog.error(LogTag.auth("codex"), "failed to persist rotated credentials; using the refreshed token for this session only: \(error.localizedDescription)")
        }
        authState = rotated
        if authStore.expectedIdentity != nil {
            if authStore.scoped(authState) == nil {
                AppLog.warn(LogTag.auth("codex"), "rotated credential no longer names this account; trying a matching login")
                throw CodexAuthError.tokenConflict
            }
        }
        return response.accessToken
    }
}

/// Fork: the API Usage row's Admin key, managed in Customize ▸ Codex like the other providers' keys.
extension CodexProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { apiUsage.authStore.keyStatus() }
    var apiKeyPlaceholder: String { "sk-admin-…" }
    var apiKeySectionTitle: String { "OpenAI Admin Key" }
    func currentAPIKey() -> String? { apiUsage.authStore.currentAPIKey() }

    func saveAPIKey(_ key: String) throws {
        try apiUsage.authStore.saveAPIKey(key)
        apiUsage.invalidate()
    }

    func deleteAPIKey() throws {
        try apiUsage.authStore.deleteAPIKey()
        apiUsage.invalidate()
    }
}
