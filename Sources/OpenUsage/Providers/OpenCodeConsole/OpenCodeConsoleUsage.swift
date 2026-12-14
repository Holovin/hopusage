import Foundation

/// Fork: the OpenCode card's Zen Balance and API Usage rows, read with the key saved in Customize ▸
/// OpenCode. The balance is asked for on every refresh; the usage export reports finished days, so it's
/// fetched at most once per the card's `APIProviderRefreshSetting` interval (a failure retries sooner),
/// and a new key or another period start fetches right away. Failures are logged and reported as a
/// warning on the OpenCode card, keeping the last good row for the same key; they never fail OpenCode.
@MainActor
final class OpenCodeConsoleUsage {
    struct Result: Equatable {
        var lines: [MetricLine] = []
        var warning: String?
    }

    /// After a failed usage export, ask again this soon rather than after the full interval.
    static let retryDelay: TimeInterval = 15 * 60

    let authStore: OpenCodeConsoleAuthStore
    let client: OpenCodeConsoleClient
    let periodStartDay: @Sendable () -> Int
    let refreshInterval: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    private let logTag: String

    private struct UsageFetch {
        var apiKey: String
        var periodStart: Date
        var retryAt: Date
        var line: MetricLine?
        var warning: String?
    }

    private var identity: (apiKey: String, value: OpenCodeConsoleMapper.Identity)?
    private var balance: (apiKey: String, line: MetricLine)?
    private var usage: UsageFetch?

    init(
        cardID: String,
        authStore: OpenCodeConsoleAuthStore? = nil,
        client: OpenCodeConsoleClient = OpenCodeConsoleClient(),
        periodStartDay: (@Sendable () -> Int)? = nil,
        refreshInterval: (@Sendable () -> TimeInterval)? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore ?? OpenCodeConsoleAuthStore(cardID: cardID)
        self.client = client
        let domain = SendableDefaults(defaults: defaults)
        self.periodStartDay = periodStartDay ?? { OpenAIAPIPeriodSetting.current(cardID: cardID, defaults: domain.defaults) }
        self.refreshInterval = refreshInterval
            ?? { APIProviderRefreshSetting.current(cardID: cardID, defaults: domain.defaults).interval }
        self.now = now
        logTag = LogTag.plugin(cardID)
    }

    /// A row source with no key store behind it: it never reads a saved key, so it never calls OpenCode.
    static func inert(cardID: String) -> OpenCodeConsoleUsage {
        OpenCodeConsoleUsage(cardID: cardID, authStore: OpenCodeConsoleAuthStore(cardID: cardID, files: EmptyTextFiles()))
    }

    /// Forget every answer, so the next refresh asks OpenCode again (after the key changed).
    func invalidate() {
        identity = nil
        balance = nil
        usage = nil
    }

    func current() async -> Result {
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            invalidate()
            return Result()
        }
        let apiKey = auth.apiKey
        // Answers for another key never carry over.
        if identity?.apiKey != apiKey { identity = nil }
        if balance?.apiKey != apiKey { balance = nil }
        if usage?.apiKey != apiKey { usage = nil }

        let me: OpenCodeConsoleMapper.Identity
        do {
            me = try await loadIdentity(apiKey: apiKey)
        } catch {
            AppLog.error(logTag, "OpenCode API key check failed: \(error.localizedDescription)")
            let kept = [balance?.line, usage?.line].compactMap { $0 }
            return Result(lines: kept, warning: "OpenCode API: \(error.localizedDescription)")
        }

        var warnings: [String] = []
        var lines: [MetricLine] = []
        do {
            try Self.require(OpenCodeConsoleMapper.billingScope, in: me)
            let line = try OpenCodeConsoleMapper.balanceLine(
                try await client.fetchBillingStatus(apiKey: apiKey, workspaceID: me.workspaceID))
            balance = (apiKey, line)
        } catch {
            AppLog.error(logTag, "Zen balance refresh failed: \(error.localizedDescription)")
            warnings.append("Zen Balance: \(error.localizedDescription)")
        }
        if let line = balance?.line { lines.append(line) }

        let usageResult = await currentUsage(apiKey: apiKey, identity: me)
        if let line = usageResult.line { lines.append(line) }
        if let warning = usageResult.warning { warnings.append(warning) }
        return Result(lines: lines, warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }

    private func loadIdentity(apiKey: String) async throws -> OpenCodeConsoleMapper.Identity {
        if let identity, identity.apiKey == apiKey { return identity.value }
        let value = try OpenCodeConsoleMapper.identity(try await client.fetchIdentity(apiKey: apiKey))
        identity = (apiKey, value)
        return value
    }

    private func currentUsage(apiKey: String, identity: OpenCodeConsoleMapper.Identity) async -> (line: MetricLine?, warning: String?) {
        let start = OpenAIAPIPeriod.start(day: periodStartDay(), now: now())
        if let usage, usage.periodStart == start, now() < usage.retryAt {
            return (usage.line, usage.warning)
        }
        do {
            try Self.require(OpenCodeConsoleMapper.usageScope, in: identity)
            let models = try OpenCodeConsoleMapper.models(csv: try await client.fetchUsageExport(apiKey: apiKey), periodStart: start)
            let line = OpenCodeConsoleMapper.usageLine(models: models, periodStart: start)
            usage = UsageFetch(apiKey: apiKey, periodStart: start, retryAt: now().addingTimeInterval(refreshInterval()), line: line)
        } catch {
            AppLog.error(logTag, "API usage refresh failed: \(error.localizedDescription)")
            // Keep the last good row for the same period, flagged by the warning.
            let previous = usage?.periodStart == start ? usage?.line : nil
            let delay = min(Self.retryDelay, refreshInterval())
            usage = UsageFetch(apiKey: apiKey, periodStart: start, retryAt: now().addingTimeInterval(delay),
                               line: previous, warning: "API Usage: \(error.localizedDescription)")
        }
        return (usage?.line, usage?.warning)
    }

    private static func require(_ scope: String, in identity: OpenCodeConsoleMapper.Identity) throws {
        if let scopes = identity.scopes, !scopes.contains(scope) {
            throw OpenCodeConsoleError.missingScope(scope)
        }
    }
}
