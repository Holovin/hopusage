import Foundation

/// Fork: the API Usage row of one Claude card — the Anthropic organization's billed API spend for the
/// current period, with a per-model breakdown, read with that card's Admin key. Anthropic reports cost
/// per finished UTC day, so the row is fetched at most once per the card's `APIProviderRefreshSetting`
/// interval and reused in between; a new key or another period start fetches right away. Failures are
/// logged and reported as a warning on the Claude card; they never fail Claude. Same shape as the Codex
/// card's `OpenAIAPIUsage`.
@MainActor
final class ClaudeAPIUsage {
    typealias Result = BilledUsageRowCache.Result

    let authStore: ClaudeAPIAuthStore
    let usageClient: ClaudeAPIUsageClient
    let periodStartDay: @Sendable () -> Int
    let refreshInterval: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    private let logTag: String

    private let cache: BilledUsageRowCache

    init(
        cardID: String,
        authStore: ClaudeAPIAuthStore? = nil,
        usageClient: ClaudeAPIUsageClient = ClaudeAPIUsageClient(),
        periodStartDay: (@Sendable () -> Int)? = nil,
        refreshInterval: (@Sendable () -> TimeInterval)? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore ?? ClaudeAPIAuthStore(cardID: cardID)
        self.usageClient = usageClient
        let domain = SendableDefaults(defaults: defaults)
        self.periodStartDay = periodStartDay ?? { OpenAIAPIPeriodSetting.current(cardID: cardID, defaults: domain.defaults) }
        self.refreshInterval = refreshInterval
            ?? { APIProviderRefreshSetting.current(cardID: cardID, defaults: domain.defaults).interval }
        self.now = now
        logTag = LogTag.plugin(cardID)
        cache = BilledUsageRowCache(logTag: logTag, refreshInterval: self.refreshInterval, now: now)
    }

    /// A row source with no key store behind it: it never reads a saved key, so it never calls Anthropic.
    static func inert(cardID: String) -> ClaudeAPIUsage {
        ClaudeAPIUsage(cardID: cardID, authStore: ClaudeAPIAuthStore(cardID: cardID, files: EmptyTextFiles()))
    }

    /// Forget the last fetch, so the next refresh asks Anthropic again (after the key changed).
    func invalidate() {
        cache.invalidate()
    }

    func current() async -> Result {
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            cache.invalidate()
            return Result()
        }
        let start = OpenAIAPIPeriod.start(day: periodStartDay(), now: now())
        return await cache.current(apiKey: auth.apiKey, periodStart: start, rateLimit: Self.rateLimit) {
            try await fetchLine(apiKey: auth.apiKey, periodStart: start)
        }
    }

    private static func rateLimit(_ error: Error) -> BilledUsageRowCache.RateLimit? {
        guard case ClaudeAPIUsageError.rateLimited(let retryAfter) = error else { return nil }
        return .init(retryAfter: retryAfter)
    }

    /// Costs are the row itself, so their failure fails the fetch. Tokens only enrich it: without them
    /// the row shows dollars only.
    private func fetchLine(apiKey: String, periodStart: Date) async throws -> MetricLine {
        let costs = ClaudeAPIUsageMapper.costsByModel(try await usageClient.fetchCosts(since: periodStart, apiKey: apiKey))
        var tokens: [String: Int] = [:]
        var includesTokens = true
        do {
            tokens = ClaudeAPIUsageMapper.tokensByModel(
                try await usageClient.fetchMessagesUsage(since: periodStart, apiKey: apiKey))
        } catch {
            includesTokens = false
            AppLog.warn(logTag, "API usage tokens unavailable, showing dollars only: \(error.localizedDescription)")
        }
        let models = BilledUsage.items(costs: costs, tokens: tokens)
        return ClaudeAPIUsageMapper.usageLine(models: models, includesTokens: includesTokens, periodStart: periodStart)
    }
}
