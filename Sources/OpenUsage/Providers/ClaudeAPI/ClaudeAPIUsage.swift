import Foundation

/// Fork: the API Usage row of one Claude card — the Anthropic organization's billed API spend for the
/// current period, with a per-model breakdown, read with that card's Admin key. Anthropic reports cost
/// per finished UTC day, so the row is fetched at most once per the card's `APIProviderRefreshSetting`
/// interval and reused in between; a new key or another period start fetches right away. Failures are
/// logged and reported as a warning on the Claude card; they never fail Claude. Same shape as the Codex
/// card's `OpenAIAPIUsage`.
@MainActor
final class ClaudeAPIUsage {
    struct Result: Equatable {
        var line: MetricLine?
        var warning: String?
    }

    /// After a rate limit without `Retry-After`, ask again this soon rather than after the full interval.
    static let rateLimitRetryDelay: TimeInterval = 15 * 60

    let authStore: ClaudeAPIAuthStore
    let usageClient: ClaudeAPIUsageClient
    let periodStartDay: @Sendable () -> Int
    let refreshInterval: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    private let logTag: String

    private struct Fetch {
        var apiKey: String
        var periodStart: Date
        var at: Date
        var line: MetricLine?
        var warning: String?
        var retryAt: Date?
        var rateLimitStreak = 0
    }

    private var lastFetch: Fetch?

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
    }

    /// A row source with no key store behind it: it never reads a saved key, so it never calls Anthropic.
    static func inert(cardID: String) -> ClaudeAPIUsage {
        ClaudeAPIUsage(cardID: cardID, authStore: ClaudeAPIAuthStore(cardID: cardID, files: EmptyTextFiles()))
    }

    /// Forget the last fetch, so the next refresh asks Anthropic again (after the key changed).
    func invalidate() {
        lastFetch = nil
    }

    func current() async -> Result {
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            lastFetch = nil
            return Result()
        }
        let start = OpenAIAPIPeriod.start(day: periodStartDay(), now: now())
        if let last = lastFetch, last.apiKey == auth.apiKey, last.periodStart == start,
           now() < (last.retryAt ?? last.at.addingTimeInterval(refreshInterval())) {
            return Result(line: last.line, warning: last.warning)
        }

        let fetch: Fetch
        do {
            let line = try await fetchLine(apiKey: auth.apiKey, periodStart: start)
            fetch = Fetch(apiKey: auth.apiKey, periodStart: start, at: now(), line: line)
        } catch {
            AppLog.error(logTag, "API usage refresh failed: \(error.localizedDescription)")
            // Keep showing the last good row for the same key and period, flagged by the warning.
            let same = lastFetch.flatMap { $0.apiKey == auth.apiKey && $0.periodStart == start ? $0 : nil }
            let previous = same?.line
            var failed = Fetch(apiKey: auth.apiKey, periodStart: start, at: now(), line: previous,
                               warning: "API Usage: \(error.localizedDescription)")
            if case ClaudeAPIUsageError.rateLimited(let retryAfter) = error {
                failed.rateLimitStreak = (same?.rateLimitStreak ?? 0) + 1
                let delay = min(max(retryAfter ?? Self.rateLimitRetryDelay, 0), refreshInterval())
                failed.retryAt = now().addingTimeInterval(delay)
                // One rate limit over a good row is usually gone by the next try: log it, don't flag
                // the card. A repeat or an empty row still warns.
                if previous != nil, failed.rateLimitStreak == 1 {
                    failed.warning = nil
                    AppLog.info(logTag, "API usage rate limited once; keeping the last row and retrying in \(Int(delay))s")
                }
            }
            fetch = failed
        }
        lastFetch = fetch
        return Result(line: fetch.line, warning: fetch.warning)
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
        let models = ClaudeAPIUsageMapper.models(costs: costs, tokens: tokens)
        return ClaudeAPIUsageMapper.usageLine(models: models, includesTokens: includesTokens, periodStart: periodStart)
    }
}
