import Foundation

@MainActor
final class CursorProvider: SingleCardProvider {
    static let card = Provider(
        id: "cursor",
        displayName: "Grok Build",
        icon: .providerMark("cursor"),
        links: [
            .init(label: "Status", url: "https://status.cursor.com/"),
            .init(label: "Dashboard", url: "https://www.cursor.com/dashboard")
        ]
    )

    let authStore: CursorAuthStore
    let usageClient: CursorUsageClient
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing
    let spendHistoryBudget: TimeInterval
    let usageHistoryStore: CursorUsageHistoryStore

    init(
        authStore: CursorAuthStore = CursorAuthStore(),
        usageClient: CursorUsageClient = CursorUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { await ModelPricingStore.shared.current() },
        spendHistoryBudget: TimeInterval = 20,
        usageHistoryStore: CursorUsageHistoryStore = CursorUsageHistoryStore()
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
        self.pricing = pricing
        self.spendHistoryBudget = spendHistoryBudget
        self.usageHistoryStore = usageHistoryStore
    }

    static func descriptors(for provider: Provider) -> [WidgetDescriptor] {
        [
            .percent(id: "cursor.usage", provider: provider, title: "Total Usage", metricLabel: "Total usage")
                .exportingLimit("totalUsage", unit: "percent"),
            .percent(id: "cursor.auto", provider: provider, title: "Build Models", metricLabel: "Cursor Models")
                .exportingLimit("autoUsage", unit: "percent"),
            .percent(id: "cursor.api", provider: provider, title: "Other Models")
                .exportingLimit("apiUsage", unit: "percent"),
            .percent(id: "cursor.grokBot", provider: provider, title: "Grok Bot", metricLabel: "Grok Bot usage")
                .exportingLimit("grokBot", unit: "percent"),
            .boundedDollars(id: "cursor.onDemand", provider: provider, title: "Extra Usage", metricLabel: "On-demand", limit: 100, valueWord: "spent")
                .exportingLimit("onDemand", unit: "usd", source: .progressOrValue(kind: .dollars)),
            .boundedCount(id: "cursor.requests", provider: provider, title: "Requests", limit: 500,
                          suffix: "requests", periodDurationMs: CursorUsageMapper.billingPeriodMs)
                .exportingLimit("requests", unit: "requests"),
            .dollarBalance(id: "cursor.credits", provider: provider, title: "Credits", valueWord: "left")
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars)),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .accountWide,
                    estimatedCost: true,
                    sourceNote: "From your Grok Build usage history"
                )
        ] + WidgetDescriptor.spendTiles(
            provider: provider,
            valueTooltipNote: WidgetData.cursorUsageHistoryNote
        )
    }

    func hasLocalCredentials() async -> Bool {
        // Same source as `refresh()`: any auth state (state DB or keychain) counts.
        await loadOffMainActor { [authStore] in authStore.loadAuthState() } != nil
    }

    func refresh() async -> ProviderSnapshot {
        await refresh(reloadOnLoginChange: true)
    }

    private func refresh(reloadOnLoginChange: Bool) async -> ProviderSnapshot {
        guard let state = await loadOffMainActor({ [authStore] in authStore.loadAuthState() }) else {
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.notLoggedIn)
        }

        do {
            return try await probe(authState: state)
        } catch CursorAuthError.credentialsChanged where reloadOnLoginChange {
            AppLog.info(LogTag.auth("cursor"), "login changed during token refresh; reloading current login")
            return await refresh(reloadOnLoginChange: false)
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    private func probe(authState initialState: CursorAuthState) async throws -> ProviderSnapshot {
        var authState = initialState
        var accessToken = authState.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        if authStore.needsRefresh(accessToken) {
            do {
                if let refreshed = try await refreshAccessToken(authState: authState) {
                    authState.accessToken = refreshed
                    accessToken = refreshed
                } else if accessToken == nil {
                    throw CursorAuthError.notLoggedIn
                }
            } catch CursorAuthError.credentialsChanged {
                throw CursorAuthError.credentialsChanged
            } catch {
                if accessToken == nil {
                    throw error
                }
            }
        }

        guard let accessToken else {
            throw CursorAuthError.notLoggedIn
        }

        let usageResponse = try await fetchUsageWithRetry(accessToken: accessToken, authState: &authState)
        try ProviderAuthRetry.requireSuccess(
            usageResponse,
            authExpired: CursorAuthError.tokenExpired,
            requestFailed: { CursorUsageError.requestFailed($0) }
        )
        guard let usage = ProviderParse.jsonObject(usageResponse.body) else {
            throw CursorUsageError.invalidResponse
        }
        // The access token may have rotated during the usage fetch's refresh-and-retry; read the live one.
        let currentToken = authState.accessToken ?? accessToken

        let (planInfoName, planInfoUnavailable) = await fetchPlanName(accessToken: currentToken)
        let routingPlanName = CursorUsageMapper.routingPlanName(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        let displayPlanName = CursorUsageMapper.resolvedPlanName(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        let fallback = CursorUsageMapper.shouldUseRequestBasedFallback(
            usage: usage,
            planName: routingPlanName,
            planInfoUnavailable: planInfoUnavailable
        )
        if fallback.shouldFallback {
            var mapped = try await usageSummaryAndRequestResult(
                accessToken: currentToken,
                planName: displayPlanName ?? routingPlanName,
                unavailableMessage: fallback.message
            )
            if let bot = await grokBotLine(accessToken: currentToken) { mapped.lines.append(bot) }
            let history = await appendSpendLines(to: &mapped.lines, accessToken: currentToken)
            return snapshot(mapped, usageHistory: history, accessToken: currentToken)
        }

        if shouldTryGenericRequestFallback(usage: usage) {
            do {
                var mapped = try await requestBasedResult(
                    accessToken: currentToken,
                    planName: displayPlanName ?? routingPlanName,
                    unavailableMessage: "Grok Build request-based usage data unavailable. Try again later."
                )
                if let bot = await grokBotLine(accessToken: currentToken) { mapped.lines.append(bot) }
                let history = await appendSpendLines(to: &mapped.lines, accessToken: currentToken)
                return snapshot(mapped, usageHistory: history, accessToken: currentToken)
            } catch {
                AppLog.warn(LogTag.plugin("cursor"), "optional request-based usage fallback failed")
            }
        }

        // The account and routing plan are settled. Keep the untyped grant JSON on this actor.
        async let bot = grokBotLine(accessToken: currentToken)
        async let balance = fetchStripeBalanceCents(accessToken: currentToken)
        let creditGrants = await fetchCreditGrants(accessToken: currentToken)
        let stripeBalanceCents = await balance
        var mapped = try CursorUsageMapper.mapUsage(
            usage: usage,
            planName: planInfoName,
            creditGrants: creditGrants,
            stripeBalanceCents: stripeBalanceCents
        )
        mapped.plan = CursorUsageMapper.resolvedPlanLabel(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        await enrichPrimaryUsageFromSummaryIfNeeded(
            accessToken: currentToken,
            usage: usage,
            planInfoName: planInfoName,
            membershipType: authState.membershipType,
            mapped: &mapped
        )
        if let line = await bot { mapped.lines.append(line) }
        let history = await appendSpendLines(to: &mapped.lines, accessToken: currentToken)
        return snapshot(mapped, usageHistory: history, accessToken: currentToken)
    }

    /// Model-pool Enterprise/team seats often keep a usable primary usage payload but omit on-demand
    /// there. usage-summary still carries Extra Usage for those accounts.
    private func enrichPrimaryUsageFromSummaryIfNeeded(
        accessToken: String,
        usage: [String: Any],
        planInfoName: String?,
        membershipType: String?,
        mapped: inout CursorMappedUsage
    ) async {
        let needsOnDemand = !mapped.lines.contains(where: { $0.label == "On-demand" })
        let facts = CursorPlanUsageFacts(usage: usage)
        let localIsOrg = membershipType.map { CursorUsageMapper.orgMembershipTypes.contains($0) } ?? false
        // Only org / team-shaped seats: personal Pro model pools must not trigger usage-summary.
        guard localIsOrg || facts.isTeamByShape else { return }
        // Local org already fixed the badge; skip the extra call when Extra Usage is present.
        if localIsOrg, !needsOnDemand { return }

        guard let summary = await fetchOptionalJSONObject(label: "usage-summary", request: {
            try await self.usageClient.fetchUsageSummary(accessToken: accessToken)
        }) else {
            return
        }
        if !CursorUsageSummaryMapper.hasUsableSummaryPayload(summary) {
            AppLog.warn(LogTag.plugin("cursor"), "optional usage-summary response contained no usable usage fields")
            return
        }
        if needsOnDemand {
            CursorUsageSummaryMapper.appendMissingOnDemand(from: summary, to: &mapped.lines)
        }
        let summaryMembership = (summary["membershipType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        mapped.plan = CursorUsageMapper.resolvedPlanLabel(
            planInfoName: planInfoName,
            membershipType: CursorUsageMapper.preferredMembership(
                local: membershipType,
                summary: summaryMembership
            )
        ) ?? mapped.plan
    }

    /// Grok Bot uses the same Cursor account but keeps a separate weekly allowance. Missing access is
    /// normal for ineligible accounts; malformed data and request failures remain visible in diagnostics.
    private func grokBotLine(accessToken: String) async -> MetricLine? {
        guard let usage = await fetchOptionalJSONObject(label: "Grok Bot usage", request: {
            try await self.usageClient.fetchGrokBotUsage(accessToken: accessToken)
        }) else {
            return nil
        }
        guard usage["usesPooledEnterpriseAllowance"] as? Bool != true,
              usage["hasNonZeroIncludedLimit"] as? Bool != false,
              usage["includedLimitZero"] as? Bool != true
        else {
            return nil
        }
        guard let line = CursorUsageMapper.mapGrokBotUsage(usage) else {
            if usage["usagePercent"] != nil || usage["hasNonZeroIncludedLimit"] as? Bool == true ||
                usage["hasAvailableUsage"] as? Bool == true {
                AppLog.warn(LogTag.plugin("cursor"), "optional Grok Bot usage response contained invalid usage metadata")
            }
            return nil
        }
        return line
    }

    private func fetchPlanName(accessToken: String) async -> (String?, Bool) {
        guard let body = await fetchOptionalJSONObject(label: "plan", request: {
            try await self.usageClient.fetchPlan(accessToken: accessToken)
        }) else {
            return (nil, true)
        }
        guard let planInfo = body["planInfo"] as? [String: Any],
              let planName = (planInfo["planName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        else {
            AppLog.warn(LogTag.plugin("cursor"), "optional plan response contained invalid plan metadata")
            return (nil, true)
        }
        return (planName, false)
    }

    private func fetchCreditGrants(accessToken: String) async -> [String: Any]? {
        guard let body = await fetchOptionalJSONObject(label: "credit-grants", request: {
            try await self.usageClient.fetchCredits(accessToken: accessToken)
        }) else {
            return nil
        }
        // Enterprise seats often return a body without grant fields. That is not a schema error —
        // only warn when Cursor claimed grants but the payload cannot be read.
        guard let hasCreditGrants = body["hasCreditGrants"] as? Bool else {
            if body["hasCreditGrants"] != nil {
                AppLog.warn(LogTag.plugin("cursor"), "optional credit-grants response contained invalid grant metadata")
            }
            return nil
        }
        if hasCreditGrants {
            guard let totalCents = ProviderParse.number(body["totalCents"]), totalCents > 0,
                  let usedCents = ProviderParse.number(body["usedCents"]), usedCents >= 0 else {
                AppLog.warn(LogTag.plugin("cursor"), "optional credit-grants response contained invalid grant metadata")
                return nil
            }
        }
        return body
    }

    private func fetchStripeBalanceCents(accessToken: String) async -> Double {
        guard let body = await fetchOptionalJSONObject(label: "prepaid-balance", request: {
            try await self.usageClient.fetchStripeBalance(accessToken: accessToken)
        }) else {
            return 0
        }
        guard ProviderParse.number(body["customerBalance"]) != nil else {
            AppLog.warn(LogTag.plugin("cursor"), "optional prepaid-balance response contained invalid balance metadata")
            return 0
        }
        return CursorUsageMapper.stripeBalanceCents(from: body)
    }

    /// Optional endpoints enrich a usable primary snapshot; they never fail the whole provider. Keep
    /// their boundary handling in one place so transport, preparation, status, and schema failures are
    /// all visible with fixed, credential-free diagnostics.
    private func fetchOptionalJSONObject(
        label: String,
        request: () async throws -> HTTPResponse?
    ) async -> [String: Any]? {
        let body = await fetchOptionalBody(label: label, request: request)
        return decodeOptionalObject(body, label: label)
    }

    private func fetchOptionalBody(
        label: String,
        request: () async throws -> HTTPResponse?
    ) async -> Data? {
        let response: HTTPResponse?
        do {
            response = try await request()
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request failed")
            return nil
        }
        guard let response else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request could not be prepared from the current session")
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request returned HTTP \(response.statusCode)")
            return nil
        }
        return response.body
    }

    private func decodeOptionalObject(_ data: Data?, label: String) -> [String: Any]? {
        guard let data else { return nil }
        guard let body = ProviderParse.jsonObject(data) else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) response was invalid")
            return nil
        }
        return body
    }

    private func requestBasedResult(accessToken: String, planName: String?, unavailableMessage: String) async throws -> CursorMappedUsage {
        do {
            guard let response = try await usageClient.fetchRequestBasedUsage(accessToken: accessToken),
                  (200..<300).contains(response.statusCode),
                  let body = ProviderParse.jsonObject(response.body)
            else {
                throw CursorUsageError.requestBasedUnavailable(unavailableMessage)
            }
            return try CursorUsageMapper.mapRequestBasedUsage(body, planName: planName, unavailableMessage: unavailableMessage)
        } catch let error as CursorUsageError {
            throw error
        } catch {
            throw CursorUsageError.requestBasedUnavailable(unavailableMessage)
        }
    }

    private func usageSummaryAndRequestResult(
        accessToken: String,
        planName: String?,
        unavailableMessage: String
    ) async throws -> CursorMappedUsage {
        // This route always needs both responses. Keep untyped JSON local to the parent task.
        async let requestBody = fetchOptionalBody(label: "request-based usage", request: {
            try await self.usageClient.fetchRequestBasedUsage(accessToken: accessToken)
        })
        let summary = await fetchOptionalJSONObject(label: "usage-summary", request: {
            try await self.usageClient.fetchUsageSummary(accessToken: accessToken)
        })
        if let summary, !CursorUsageSummaryMapper.hasUsableSummaryPayload(summary) {
            AppLog.warn(LogTag.plugin("cursor"), "optional usage-summary response contained no usable usage fields")
        }
        let requestUsage = decodeOptionalObject(await requestBody, label: "request-based usage")
        if let requestUsage, !CursorUsageSummaryMapper.hasUsableRequestPayload(requestUsage) {
            AppLog.warn(LogTag.plugin("cursor"), "optional request-based usage response contained no usable usage fields")
        }
        return try CursorUsageSummaryMapper.map(
            summary: summary,
            requestUsage: requestUsage,
            planName: planName,
            unavailableMessage: unavailableMessage
        )
    }

    private func shouldTryGenericRequestFallback(usage: [String: Any]) -> Bool {
        CursorPlanUsageFacts(usage: usage).shouldTryGenericRequestFallback
    }

    private func snapshot(
        _ mapped: CursorMappedUsage,
        usageHistory: SpendHistory? = nil,
        accessToken: String
    ) -> ProviderSnapshot {
        var snapshot = ProviderSnapshot.make(
            provider: provider,
            plan: mapped.plan,
            lines: mapped.lines,
            refreshedAt: now(),
            usageHistory: usageHistory?.usage,
            warning: usageHistory?.hasPartialDays == true ? Self.incompleteSpendHistoryWarning : nil
        )
        snapshot.lineTitles = mapped.lineTitles.isEmpty ? nil : mapped.lineTitles
        // Which Cursor user this reading belongs to (hashed, never the raw subject), so last-good
        // history is never carried over to a different account after a sign-in switch.
        snapshot.producedByAccount = CursorAuthStore.tokenSubject(accessToken)
            .map(JSONLScanCachePaths.stableFingerprint)
        return snapshot
    }
}
