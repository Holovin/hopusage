import Foundation

/// Fork: the API Usage row of one Codex card — the OpenAI organization's billed spend for the current
/// period, with a per-project breakdown, read with that card's Admin key. Codex refreshes every few
/// minutes, but these numbers are daily and delayed, so the row is fetched at most once per the card's
/// `APIProviderRefreshSetting` interval and reused in between. A new key or another period start fetches
/// right away. Failures are logged and reported as a warning on the Codex card; they never fail Codex.
@MainActor
final class OpenAIAPIUsage {
    typealias Result = BilledUsageRowCache.Result

    /// Project names rarely change; refetch them at most once a day.
    static let projectNamesTTL: TimeInterval = 24 * 60 * 60

    let authStore: OpenAIAPIAuthStore
    let usageClient: OpenAIAPIUsageClient
    let periodStartDay: @Sendable () -> Int
    let refreshInterval: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    private let logTag: String

    private let cache: BilledUsageRowCache
    private var projectNames: (names: [String: String], fetchedAt: Date, apiKey: String)?

    init(
        cardID: String,
        authStore: OpenAIAPIAuthStore? = nil,
        usageClient: OpenAIAPIUsageClient = OpenAIAPIUsageClient(),
        periodStartDay: (@Sendable () -> Int)? = nil,
        refreshInterval: (@Sendable () -> TimeInterval)? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore ?? OpenAIAPIAuthStore(cardID: cardID)
        self.usageClient = usageClient
        // `defaults` is the app's domain; the CLI passes it in because its own `.standard` is empty.
        let domain = SendableDefaults(defaults: defaults)
        self.periodStartDay = periodStartDay ?? { OpenAIAPIPeriodSetting.current(cardID: cardID, defaults: domain.defaults) }
        self.refreshInterval = refreshInterval
            ?? { APIProviderRefreshSetting.current(cardID: cardID, defaults: domain.defaults).interval }
        self.now = now
        logTag = LogTag.plugin(cardID)
        cache = BilledUsageRowCache(logTag: logTag, refreshInterval: self.refreshInterval, now: now)
    }

    /// A row source with no key store behind it: it never reads a saved key, so it never calls OpenAI.
    static func inert(cardID: String) -> OpenAIAPIUsage {
        OpenAIAPIUsage(cardID: cardID, authStore: OpenAIAPIAuthStore(cardID: cardID, files: EmptyTextFiles()))
    }

    /// Forget the last fetch, so the next refresh asks OpenAI again (after the key changed).
    func invalidate() {
        cache.invalidate()
        projectNames = nil
    }

    func current() async -> Result {
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            // Not `invalidate()`: the project names stay valid if the key comes back.
            cache.invalidate()
            return Result()
        }
        let start = OpenAIAPIPeriod.start(day: periodStartDay(), now: now())
        return await cache.current(apiKey: auth.apiKey, periodStart: start, rateLimit: Self.rateLimit) {
            try await fetchLine(apiKey: auth.apiKey, periodStart: start)
        }
    }

    private static func rateLimit(_ error: Error) -> BilledUsageRowCache.RateLimit? {
        guard case OpenAIAPIUsageError.rateLimited(let code, let retryAfter) = error else { return nil }
        return .init(retryAfter: retryAfter, alwaysWarns: code == "insufficient_quota")
    }

    /// Costs are the row itself, so their failure fails the fetch. Tokens and project names only enrich
    /// it: without them the row shows dollars only, or project ids instead of names.
    private func fetchLine(apiKey: String, periodStart: Date) async throws -> MetricLine {
        let costs = OpenAIAPIUsageMapper.costsByProject(try await usageClient.fetchCosts(since: periodStart, apiKey: apiKey))

        var tokens: [String: Int] = [:]
        var includesTokens = true
        do {
            tokens = OpenAIAPIUsageMapper.tokensByProject(
                try await usageClient.fetchCompletionsUsage(since: periodStart, apiKey: apiKey))
        } catch {
            includesTokens = false
            AppLog.warn(logTag, "API usage tokens unavailable, showing dollars only: \(error.localizedDescription)")
        }

        let names = await loadProjectNames(apiKey: apiKey)
        let projects = OpenAIAPIUsageMapper.projects(costs: costs, tokens: tokens, names: names)
        return OpenAIAPIUsageMapper.usageLine(projects: projects, includesTokens: includesTokens, periodStart: periodStart)
    }

    private func loadProjectNames(apiKey: String) async -> [String: String] {
        if let cached = projectNames, cached.apiKey == apiKey,
           now().timeIntervalSince(cached.fetchedAt) < Self.projectNamesTTL {
            return cached.names
        }
        do {
            let names = try await usageClient.fetchProjectNames(apiKey: apiKey)
            projectNames = (names, now(), apiKey)
            return names
        } catch {
            AppLog.warn(logTag, "API usage project names unavailable, showing ids: \(error.localizedDescription)")
            return projectNames?.apiKey == apiKey ? projectNames?.names ?? [:] : [:]
        }
    }
}

/// A file store that holds nothing and accepts nothing — the key store of an inert `OpenAIAPIUsage`
/// or `ClaudeAPIUsage`.
struct EmptyTextFiles: TextFileAccessing {
    struct Unavailable: Error {}

    func exists(_ path: String) -> Bool { false }
    func readTextIfPresent(_ path: String) throws -> String? { nil }
    func readText(_ path: String) throws -> String { throw Unavailable() }
    func writeText(_ path: String, _ text: String) throws { throw Unavailable() }
    func remove(_ path: String) throws {}
}
