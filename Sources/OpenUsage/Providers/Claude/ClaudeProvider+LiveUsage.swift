import CryptoKit
import Foundation

extension ClaudeProvider {
    /// The plan Anthropic's profile endpoint reports for the current access token. Claude Code stamps
    /// `subscriptionType` / `rateLimitTier` into the login at sign-in and never updates them (a token refresh
    /// only rotates the tokens), so after a Max 5x → 20x upgrade the stored plan stays "Max 5x" until the
    /// user re-logs in (issue #1258). The profile is the live source. `/api/oauth/usage` rate-limits
    /// aggressively, so the lookup runs at most once per access token — including a failed attempt, which
    /// keeps the stored plan until the token rotates — and reuses the identity-verification profile when
    /// that already ran, so multi-account cards make no extra request at all.
    fileprivate struct LivePlan {
        var accessTokenFingerprint: Data
        /// `nil` when the lookup failed or the profile carried no organization; the stored plan is shown.
        var plan: String?
        var organizationUUID: String?
    }

    @MainActor
    final class LiveUsageState {
        /// Last successful live-usage result and a rate-limit cooldown, carried across refreshes (the provider
        /// is a long-lived singleton). `/api/oauth/usage` rate-limits aggressively, so on a 429 we serve the
        /// last-good bars with a staleness note instead of blanking the dashboard, and skip the live call
        /// entirely until the cooldown expires so we don't keep hammering an endpoint that's already limiting
        /// us. Mirrors the legacy plugin's `cachedUsageData` + `rateLimitedUntilMs`.
        fileprivate var cachedCredentialFingerprint: Data?
        fileprivate var verifiedCredentialFingerprint: Data?
        fileprivate var lastGoodUsage: ClaudeMappedUsage?
        fileprivate var rateLimitedUntil: Date?
        /// The account-stamped snapshot painted from the launch cache (see `adoptLaunchSnapshot`). Held in
        /// memory only, so the first 429 after a relaunch can keep the painted limits instead of a bare badge.
        /// A successful live fetch discards it; only a login verified against the card's account consumes it.
        fileprivate var pendingLaunchSnapshot: ProviderSnapshot?
        fileprivate var livePlan: LivePlan?
    }

    private static let rateLimitCooldown: TimeInterval = 5 * 60

    func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot) {
        liveState.pendingLaunchSnapshot = snapshot
    }

    func fetchLiveUsage(
        state: inout ClaudeCredentialState,
        credentialGeneration: inout ClaudeCredentialGeneration
    ) async throws -> ClaudeMappedUsage {
        var expectedGeneration = credentialGeneration
        defer { credentialGeneration = expectedGeneration }
        activateLiveUsageCache(for: state.oauth)

        // Inside an active rate-limit cooldown, skip the live call and serve the last-good usage so a
        // constantly-limited endpoint doesn't blank the dashboard (and we don't pile on more 429s).
        if let until = liveState.rateLimitedUntil, now() < until {
            AppLog.info(LogTag.plugin("claude"), "rate-limited (cooldown active, serving \(liveState.lastGoodUsage == nil ? "badge" : "last-good usage"))")
            return rateLimitedSnapshot(credentials: state.oauth, retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up)))
        }
        let claimEpoch = resetClaimEpoch

        if authStore.needsRefresh(state.oauth),
           let refreshToken = state.oauth.refreshToken,
           !refreshToken.isEmpty {
            let refreshed = try await refreshAccessToken(
                state: &state,
                refreshToken: refreshToken,
                expectedGeneration: expectedGeneration
            )
            state.oauth.accessToken = refreshed.accessToken
            if refreshed.persisted { expectedGeneration = expectedGeneration.replacing(state) }
        }

        var working = state
        defer { state = working }
        var verificationResponse = try await verifyAccountIfNeeded(credentials: working.oauth)
        let response = try await ProviderAuthRetry.fetch(
            token: working.oauth.accessToken ?? "",
            attempt: { accessToken in
                if let response = verificationResponse {
                    verificationResponse = nil
                    return response
                }
                return try await self.usageClient.fetchUsage(
                    accessToken: accessToken, config: self.authStore.oauthConfig()
                )
            },
            refreshAccessToken: {
                if working.source == .swapVault {
                    throw ClaudeAuthError.swapTokenExpired
                }
                if working.source == .desktop {
                    throw ClaudeAuthError.desktopTokenExpired
                }
                guard let refreshToken = working.oauth.refreshToken, !refreshToken.isEmpty else {
                    throw ClaudeAuthError.tokenExpired
                }
                let refreshed = try await self.refreshAccessToken(
                    state: &working,
                    refreshToken: refreshToken,
                    expectedGeneration: expectedGeneration
                )
                if refreshed.persisted {
                    expectedGeneration = expectedGeneration.replacing(working)
                }
                // `refreshAccessToken` already moved `working` onto the rotated token.
                verificationResponse = try await self.verifyAccountIfNeeded(credentials: working.oauth)
                return refreshed.accessToken
            },
            connectionFailed: ClaudeUsageError.connectionFailed,
            authExpired: ClaudeAuthError.tokenExpired
        )

        let forceDesktopGeneration = working.source == .desktop
        try await checkCredentialGeneration(expectedGeneration, forceDesktopFallback: forceDesktopGeneration)

        // 429 can come back from either attempt; the helper hands both through unchanged. Start a cooldown
        // (respecting Retry-After) and serve the last-good usage rather than a bare badge.
        if response.statusCode == 429 {
            let retryAfterSeconds = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: now())
            liveState.rateLimitedUntil = now().addingTimeInterval(TimeInterval(retryAfterSeconds ?? Int(Self.rateLimitCooldown)))
            adoptPendingLaunchUsageIfVerified(credentials: working.oauth)
            AppLog.info(LogTag.plugin("claude"), "rate-limited (serving \(liveState.lastGoodUsage == nil ? "badge" : "last-good usage"))")
            return rateLimitedSnapshot(credentials: working.oauth, retryAfterSeconds: retryAfterSeconds)
        }

        var mapped = try ClaudeUsageMapper.mapUsageResponse(response, credentials: working.oauth, now: now())
        if let previous = liveState.lastGoodUsage?.lines,
           Self.limitsDroppedUnexpectedly(previous: previous, current: mapped.lines, now: now()),
           resetGrantsCheck != nil {
            // Fork: a limit dropped before its reset (likely a reset spent elsewhere): re-read the grants
            // now. The held status stays, so a failed re-read still shows the last count.
            resetGrantsCheck?.checkedAt = .distantPast
            AppLog.info(LogTag.plugin("claude"), "limit dropped before its reset; re-checking reset grants")
        }
        if let resetGrants = try await resetGrantsLine(
            credentials: working.oauth, expectedGeneration: expectedGeneration,
            forceDesktopFallback: forceDesktopGeneration
        ) {
            mapped.lines.append(resetGrants)
        }
        // Only after the usage call succeeded: the token is known-good, so a profile failure here is a
        // label problem, never an auth signal, and it must not take the bars down with it.
        if let plan = await resolveLivePlan(credentials: working.oauth) {
            mapped.plan = plan
        }
        try await checkCredentialGeneration(expectedGeneration, forceDesktopFallback: forceDesktopGeneration)
        // A claim that landed during this fetch makes these pre-claim meters; don't cache them over the
        // post-claim refresh's.
        if resetClaimEpoch == claimEpoch {
            liveState.lastGoodUsage = mapped
            liveState.rateLimitedUntil = nil
        }
        liveState.pendingLaunchSnapshot = nil
        return mapped
    }

    private func verifyAccountIfNeeded(credentials: ClaudeOAuth) async throws -> HTTPResponse? {
        guard let identity = authStore.expectedIdentityKey,
              let fingerprint = verificationFingerprint(credentials)
        else { return nil }
        let accessToken = credentials.accessToken ?? ""
        guard liveState.verifiedCredentialFingerprint != fingerprint else { return nil }
        switch try await usageClient.verifyAccount(
            accessToken: accessToken, expectedIdentityKey: identity, config: authStore.oauthConfig()
        ) {
        case .failed(let response):
            return response
        case .verified(let profile):
            liveState.verifiedCredentialFingerprint = fingerprint
            // Record the plan right away so it also reaches a rate-limited badge when the usage call that
            // follows 429s, and so the post-usage lookup below finds it and makes no request of its own.
            rememberLivePlan(from: profile, credentials: credentials)
            return nil
        }
    }

    /// Account + organization identity bound to the access token; `nil` when the card has no complete
    /// identity to verify against.
    private func verificationFingerprint(_ credentials: ClaudeOAuth) -> Data? {
        guard let identity = authStore.expectedIdentityKey,
              identity.split(separator: "|").count == 2
        else { return nil }
        let accessToken = credentials.accessToken ?? ""
        return Data(SHA256.hash(data: Data("\(identity)\u{0}\(accessToken)".utf8)))
    }

    /// Seeds `lastGoodUsage` from the launch snapshot for a relaunch's first 429, but only for a login
    /// this process verified against the card's account and organization. Local spend tiles and any
    /// earlier rate-limit notice are left out (`snapshotWithLocalUsage` recomputes the tiles), and a
    /// window whose reset has already passed is dropped rather than shown with its pre-reset value, as is
    /// any reset grant whose deadline has passed.
    private func adoptPendingLaunchUsageIfVerified(credentials: ClaudeOAuth) {
        guard liveState.lastGoodUsage == nil,
              let snapshot = liveState.pendingLaunchSnapshot,
              let fingerprint = verificationFingerprint(credentials),
              liveState.verifiedCredentialFingerprint == fingerprint
        else { return }
        liveState.pendingLaunchSnapshot = nil
        let now = now()
        let lines = snapshot.lines.compactMap { line -> MetricLine? in
            guard ClaudeUsageMapper.liveLimitLabels.contains(line.label) else { return nil }
            switch line {
            case .progress(_, _, _, _, let resetsAt?, _, _, _) where resetsAt <= now:
                return nil
            default:
                return ClaudeUsageMapper.droppingElapsedResetGrants(line, now: now)
            }
        }
        guard !lines.isEmpty else { return }
        AppLog.info(LogTag.plugin("claude"), "rate-limited after launch; keeping cached limits")
        liveState.lastGoodUsage = ClaudeMappedUsage(
            plan: cachedLivePlan(for: credentials) ?? snapshot.plan
                ?? ClaudeUsageMapper.formatPlan(
                    subscriptionType: credentials.subscriptionType,
                    rateLimitTier: credentials.rateLimitTier
                ),
            lines: lines
        )
    }

    /// Live plan for the given login, fetching the profile at most once per access token.
    private func resolveLivePlan(credentials: ClaudeOAuth) async -> String? {
        if let cached = livePlan(for: credentials) {
            return cached.plan
        }
        let profile: ClaudeAccountProfile
        do {
            let response = try await usageClient.fetchProfile(
                accessToken: credentials.accessToken ?? "", config: authStore.oauthConfig()
            )
            profile = try ClaudeUsageClient.decodeProfile(response)
        } catch {
            // A cancelled refresh is not a verdict on the endpoint; let the next refresh try again.
            guard !Task.isCancelled else { return nil }
            AppLog.warn(LogTag.plugin("claude"), "live plan lookup failed; showing the stored plan until the token rotates: \(error.localizedDescription)")
            liveState.livePlan = LivePlan(accessTokenFingerprint: Self.accessTokenFingerprint(credentials), plan: nil)
            return nil
        }
        return rememberLivePlan(from: profile, credentials: credentials)
    }

    @discardableResult
    private func rememberLivePlan(from profile: ClaudeAccountProfile, credentials: ClaudeOAuth) -> String? {
        let plan = ClaudeUsageMapper.formatLivePlan(profile: profile, credentials: credentials)
        if plan == nil {
            AppLog.info(LogTag.plugin("claude"), "live profile carries no organization plan; showing the stored plan")
        }
        liveState.livePlan = LivePlan(
            accessTokenFingerprint: Self.accessTokenFingerprint(credentials), plan: plan,
            organizationUUID: profile.organization?.uuid
        )
        return plan
    }

    /// The organization the profile reported for this access token, without making a request.
    func cachedOrganizationUUID(for credentials: ClaudeOAuth) -> String? {
        livePlan(for: credentials)?.organizationUUID
    }

    /// Cached live plan for the login, without making a request (the rate-limited paths use this).
    private func cachedLivePlan(for credentials: ClaudeOAuth) -> String? {
        livePlan(for: credentials)?.plan
    }

    /// The profile answer cached for this exact access token.
    private func livePlan(for credentials: ClaudeOAuth) -> LivePlan? {
        guard let livePlan = liveState.livePlan, livePlan.accessTokenFingerprint == Self.accessTokenFingerprint(credentials) else {
            return nil
        }
        return livePlan
    }

    private static func accessTokenFingerprint(_ credentials: ClaudeOAuth) -> Data {
        Data(SHA256.hash(data: Data((credentials.accessToken ?? "").utf8)))
    }

    /// Last-good usage with an appended staleness note when we have it; otherwise the plain rate-limited
    /// badge (no successful fetch yet this run). `lastGoodUsage` only ever holds a clean `mapUsageResponse`
    /// result (never a rate-limited snapshot), so the note is never duplicated and no stale spend tiles
    /// ride along — `probe` appends those fresh after this returns.
    private func rateLimitedSnapshot(credentials: ClaudeOAuth, retryAfterSeconds: Int?) -> ClaudeMappedUsage {
        guard var mapped = liveState.lastGoodUsage else {
            var mapped = ClaudeUsageMapper.rateLimitedUsage(credentials: credentials, retryAfterSeconds: retryAfterSeconds)
            if let plan = cachedLivePlan(for: credentials) {
                mapped.plan = plan
            }
            return mapped
        }
        mapped.lines.append(ClaudeUsageMapper.rateLimitedNote(retryAfterSeconds: retryAfterSeconds))
        mapped.warning = ClaudeUsageMapper.rateLimitedWarning(retryAfterSeconds: retryAfterSeconds)
        return mapped
    }

    /// Cache state belongs to the complete access + refresh credential pair. A login change therefore
    /// clears both last-good usage and cooldown, even when the two accounts share an access token.
    /// The live plan is deliberately left alone: it is keyed by access token, and a card that probes a
    /// rejected foreign login before its own one every refresh must not re-fetch the profile each time.
    private func activateLiveUsageCache(for credentials: ClaudeOAuth) {
        let fingerprint = Self.credentialFingerprint(credentials)
        guard liveState.cachedCredentialFingerprint != fingerprint else { return }
        liveState.cachedCredentialFingerprint = fingerprint
        liveState.lastGoodUsage = nil
        liveState.rateLimitedUntil = nil
    }

    /// A claim changed which grants exist, so re-read them on the next refresh. Bumping the epoch stops
    /// a read that started before the claim from caching its pre-claim answer.
    func forgetGrantsAfterResetClaim() {
        resetGrantsCheck = nil
        resetClaimEpoch += 1
    }

    /// A claim changed the limits too, so also drop the last-good usage and any 429 cooldown. Otherwise
    /// the post-claim refresh could serve pre-claim meters from cache.
    func forgetUsageAfterResetClaim() {
        forgetGrantsAfterResetClaim()
        liveState.lastGoodUsage = nil
        liveState.rateLimitedUntil = nil
    }

    static func credentialFingerprint(_ credentials: ClaudeOAuth) -> Data {
        let access = Data((credentials.accessToken ?? "").utf8)
        let refresh = Data((credentials.refreshToken ?? "").utf8)
        var pair = Data(SHA256.hash(data: access))
        pair.append(contentsOf: SHA256.hash(data: refresh))
        return Data(SHA256.hash(data: pair))
    }

    struct RefreshedAccess {
        var accessToken: String
        var persisted: Bool
    }

    func refreshAccessToken(
        state: inout ClaudeCredentialState,
        refreshToken: String,
        expectedGeneration: ClaudeCredentialGeneration
    ) async throws -> RefreshedAccess {
        AppLog.info(LogTag.auth("claude"), "token refresh attempt")
        let response = try await usageClient.refreshToken(refreshToken, config: authStore.oauthConfig())
        if response.statusCode == 400 || response.statusCode == 401 {
            let body = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
            let errorCode = body?["error"] as? String ?? body?["error_description"] as? String
            if errorCode == "invalid_grant" {
                AppLog.warn(LogTag.auth("claude"), "session expired (invalid_grant)")
                throw ClaudeAuthError.sessionExpired
            }
            // A 400/401 without a recognized OAuth error code isn't necessarily an expired token — it
            // can be an HTML proxy/WAF page or a gateway error. Surface the HTTP status rather than
            // telling the user to re-login (which can't fix a transport/infra failure).
            throw ClaudeUsageError.requestFailed(response.statusCode)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw ClaudeUsageError.requestFailed(response.statusCode)
        }
        // NEVER log decoded.accessToken / refreshToken — only the fact that a rotation happened.
        let decoded = try JSONDecoder().decode(ClaudeRefreshResponse.self, from: response.body)
        let previousOAuth = state.oauth
        state.oauth.accessToken = decoded.accessToken
        if let refreshToken = decoded.refreshToken {
            state.oauth.refreshToken = refreshToken
        }
        if let expiresIn = decoded.expiresIn {
            state.oauth.expiresAt = now().timeIntervalSince1970 * 1000 + expiresIn * 1000
        }
        // Fail loudly: a swallowed save leaves the OLD refresh token on disk after a rotation, so the
        // next launch refreshes with a server-invalidated token and the user sees a misleading
        // "session expired". The refreshed token still works for this session, so we log and continue
        // rather than fail the live fetch.
        let persisted: Bool
        do {
            guard try await Task.detached(priority: .utility, operation: { [authStore, state] in
                try authStore.save(state, ifUnchanged: expectedGeneration)
            }).value else {
                throw ClaudeAuthError.credentialsChanged
            }
            persisted = true
        } catch let error as ClaudeAuthError where error == .credentialsChanged {
            throw error
        } catch {
            AppLog.error(LogTag.auth("claude"), "failed to persist rotated credentials; using the refreshed token for this session only: \(error.localizedDescription)")
            persisted = false
        }
        if liveState.cachedCredentialFingerprint == Self.credentialFingerprint(previousOAuth) {
            liveState.cachedCredentialFingerprint = Self.credentialFingerprint(state.oauth)
        }
        if resetGrantsCheck?.credentialFingerprint == Self.credentialFingerprint(previousOAuth) {
            resetGrantsCheck?.credentialFingerprint = Self.credentialFingerprint(state.oauth)
        }
        AppLog.info(LogTag.auth("claude"), "token refresh ok (rotated)")
        return RefreshedAccess(accessToken: decoded.accessToken, persisted: persisted)
    }
}
