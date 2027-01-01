import Foundation

/// Fork: the OpenCode card's API Balance row, read with the key saved in Customize ▸ OpenCode. The
/// balance is asked for on every refresh; the usage export (the last 30 days, today included) changes
/// slowly, so it's fetched at most once per the card's `APIProviderRefreshSetting` interval (a
/// failure retries sooner), and a new key fetches right away. Failures are logged and reported as a
/// warning on the OpenCode card, keeping the last good row for the same key; they fail OpenCode only when it has nothing else to show.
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
    let refreshInterval: @Sendable () -> TimeInterval
    let now: @Sendable () -> Date
    private let logTag: String

    private struct UsageFetch {
        var apiKey: String
        var retryAt: Date
        var models: [BilledUsageItem]?
        var warning: String?
    }

    private var identity: (apiKey: String, value: OpenCodeConsoleMapper.Identity)?
    private var balance: (apiKey: String, dollars: Double)?
    private var usage: UsageFetch?
    private var generation = 0

    init(
        cardID: String,
        authStore: OpenCodeConsoleAuthStore? = nil,
        client: OpenCodeConsoleClient = OpenCodeConsoleClient(),
        refreshInterval: (@Sendable () -> TimeInterval)? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore ?? OpenCodeConsoleAuthStore(cardID: cardID)
        self.client = client
        let domain = SendableDefaults(defaults: defaults)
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
        generation &+= 1
        identity = nil
        balance = nil
        usage = nil
    }

    func current() async -> Result {
        generation &+= 1
        let request = generation
        let key = await loadOffMainActor { [authStore] in authStore.currentAPIKey() }
        guard request == generation, !Task.isCancelled else { return Result() }
        guard let apiKey = key else {
            invalidate()
            return Result()
        }
        // Answers for another key never carry over.
        if identity?.apiKey != apiKey { identity = nil }
        if balance?.apiKey != apiKey { balance = nil }
        if usage?.apiKey != apiKey { usage = nil }

        let me: OpenCodeConsoleMapper.Identity
        do {
            if let identity, identity.apiKey == apiKey {
                me = identity.value
            } else {
                me = try OpenCodeConsoleMapper.identity(try await client.fetchIdentity(apiKey: apiKey))
                guard request == generation, !Task.isCancelled else { return Result() }
                identity = (apiKey, me)
            }
        } catch {
            guard request == generation, !Task.isCancelled else { return Result() }
            AppLog.error(logTag, "OpenCode API key check failed: \(error.localizedDescription)")
            let kept = OpenCodeConsoleMapper.line(models: usage?.models, balance: balance?.dollars)
            return Result(lines: kept.map { [$0] } ?? [], warning: "OpenCode API: \(error.localizedDescription)")
        }

        var warnings: [String] = []
        do {
            try Self.require(OpenCodeConsoleMapper.billingScope, in: me)
            let dollars = try OpenCodeConsoleMapper.balance(
                try await client.fetchBillingStatus(apiKey: apiKey, workspaceID: me.workspaceID))
            guard request == generation, !Task.isCancelled else { return Result() }
            balance = (apiKey, dollars)
        } catch {
            guard request == generation, !Task.isCancelled else { return Result() }
            AppLog.error(logTag, "Zen balance refresh failed: \(error.localizedDescription)")
            forgetIdentityIfDenied(error)
            warnings.append("Zen balance: \(error.localizedDescription)")
        }

        let usageResult = await currentUsage(apiKey: apiKey, identity: me)
        guard request == generation, !Task.isCancelled else { return Result() }
        if let warning = usageResult.warning { warnings.append(warning) }
        let line = OpenCodeConsoleMapper.line(models: usageResult.models, balance: balance?.dollars)
        return Result(lines: line.map { [$0] } ?? [], warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }

    private func currentUsage(apiKey: String, identity: OpenCodeConsoleMapper.Identity) async -> (models: [BilledUsageItem]?, warning: String?) {
        let request = generation
        if let usage, now() < usage.retryAt {
            return (usage.models, usage.warning)
        }
        do {
            try Self.require(OpenCodeConsoleMapper.usageScope, in: identity)
            let data = try await client.fetchUsageExport(apiKey: apiKey)
            guard request == generation, !Task.isCancelled else { return (nil, nil) }
            let models = try await OpenCodeConsoleMapper.parseExport(data)
            guard request == generation, !Task.isCancelled else { return (nil, nil) }
            usage = UsageFetch(apiKey: apiKey, retryAt: now().addingTimeInterval(refreshInterval()), models: models)
        } catch {
            guard request == generation, !Task.isCancelled else { return (nil, nil) }
            AppLog.error(logTag, "API usage refresh failed: \(error.localizedDescription)")
            forgetIdentityIfDenied(error)
            // Keep the last good spend, flagged by the warning.
            let delay = min(Self.retryDelay, refreshInterval())
            usage = UsageFetch(apiKey: apiKey, retryAt: now().addingTimeInterval(delay), models: usage?.models,
                               warning: "API usage: \(error.localizedDescription)")
        }
        return (usage?.models, usage?.warning)
    }

    /// A missing permission may be granted later in the Console: ask `/v2/me` again next time instead
    /// of trusting the scopes read when the key was first used.
    private func forgetIdentityIfDenied(_ error: Error) {
        switch error as? OpenCodeConsoleError {
        case .missingScope, .forbidden: identity = nil
        default: break
        }
    }

    private static func require(_ scope: String, in identity: OpenCodeConsoleMapper.Identity) throws {
        if let scopes = identity.scopes, !scopes.contains(scope) {
            throw OpenCodeConsoleError.missingScope(scope)
        }
    }
}
