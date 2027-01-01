import Foundation

/// Fork: when the Codex and Claude cards' API Usage rows ask their billing API again, and what they show
/// after a failure. One fetch is reused for the card's refresh interval; a new key or another period
/// start fetches right away. A class, so overlapping refreshes share one state across the fetch.
@MainActor
final class BilledUsageRowCache {
    /// What the card's snapshot adds: the row (nil without a key or before the first success) and a
    /// warning when the last fetch failed.
    struct Result: Equatable {
        var line: MetricLine?
        var warning: String?
    }

    /// An HTTP 429. `alwaysWarns` flags the card even on the first one (an exhausted quota).
    struct RateLimit {
        var retryAfter: TimeInterval?
        var alwaysWarns = false
    }

    /// After a rate limit without `Retry-After`, ask again this soon rather than after the full interval.
    static let rateLimitRetryDelay: TimeInterval = 15 * 60

    private struct Fetch {
        var apiKey: String
        var periodStart: Date
        var at: Date
        var line: MetricLine?
        var warning: String?
        /// Set after a rate limit: ask again from then on instead of after the full interval.
        var retryAt: Date?
        /// Rate limits in a row for this key and period.
        var rateLimitStreak = 0
    }

    private var lastFetch: Fetch?
    private(set) var generation = 0
    private let logTag: String
    private let refreshInterval: @Sendable () -> TimeInterval
    private let now: @Sendable () -> Date

    init(logTag: String, refreshInterval: @escaping @Sendable () -> TimeInterval, now: @escaping @Sendable () -> Date) {
        self.logTag = logTag
        self.refreshInterval = refreshInterval
        self.now = now
    }

    /// Forget the last fetch, so the next `current` fetches again.
    func invalidate() {
        generation &+= 1
        lastFetch = nil
    }

    /// The last fetch while it's still valid, else a new one. `rateLimit` picks the 429s out of the
    /// errors `fetch` throws.
    func current(
        loadKey: () async -> String?, periodStart start: () -> Date,
        rateLimit: (Error) -> RateLimit?,
        fetch fetchLine: (String, Date) async throws -> MetricLine
    ) async -> Result {
        guard !Task.isCancelled else { return Result() }
        generation &+= 1
        let request = generation
        let key = await loadKey()
        guard request == generation, !Task.isCancelled else { return Result() }
        guard let apiKey = key else {
            lastFetch = nil
            return Result()
        }
        let periodStart = start()
        if let last = lastFetch, last.apiKey == apiKey, last.periodStart == periodStart,
           now() < (last.retryAt ?? last.at.addingTimeInterval(refreshInterval())) {
            return Result(line: last.line, warning: last.warning)
        }

        let fetch: Fetch
        do {
            let line = try await fetchLine(apiKey, periodStart)
            guard request == generation, !Task.isCancelled else { return Result() }
            fetch = Fetch(apiKey: apiKey, periodStart: periodStart, at: now(), line: line)
        } catch {
            guard request == generation, !Task.isCancelled, !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else { return Result() }
            AppLog.error(logTag, "API usage refresh failed: \(error.localizedDescription)")
            // Keep showing the last good row for the same key and period, flagged by the warning.
            let same = lastFetch.flatMap { $0.apiKey == apiKey && $0.periodStart == periodStart ? $0 : nil }
            let previous = same?.line
            var failed = Fetch(apiKey: apiKey, periodStart: periodStart, at: now(), line: previous,
                               warning: "API Usage: \(error.localizedDescription)")
            if let limit = rateLimit(error) {
                failed.rateLimitStreak = (same?.rateLimitStreak ?? 0) + 1
                let delay = min(max(limit.retryAfter ?? Self.rateLimitRetryDelay, 0), refreshInterval())
                failed.retryAt = now().addingTimeInterval(delay)
                // One rate limit over a good row is usually gone by the next try: log it, don't flag
                // the card. A repeat, an empty row, or an exhausted quota still warns.
                if previous != nil, failed.rateLimitStreak == 1, !limit.alwaysWarns {
                    failed.warning = nil
                    AppLog.info(logTag, "API usage rate limited once; keeping the last row and retrying in \(Int(delay))s")
                }
            }
            fetch = failed
        }
        lastFetch = fetch
        return Result(line: fetch.line, warning: fetch.warning)
    }
}
