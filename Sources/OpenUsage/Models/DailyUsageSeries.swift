import Foundation

/// A provider-neutral per-day token/cost series — the shared carrier every spend-tracking provider
/// funnels through `SpendTileMapper` (the Today / Yesterday / Last 30 Days tiles and the Usage Trend
/// chart).
///
/// Sources build it from very different inputs and hand `SpendTileMapper` the same shape so the tiles
/// render identically regardless of origin: Claude/Codex/Grok from their native log scanners, Cursor
/// from its usage history.
///
/// These are internal types with no serialization impact: the local HTTP API serializes `MetricLine`,
/// not these.
struct DailyUsageEntry: Hashable, Sendable, Codable {
    var date: String
    var totalTokens: Int
    var costUSD: Double?
}

struct DailyUsageSeries: Hashable, Sendable, Codable {
    var daily: [DailyUsageEntry]
}

/// The calendar window shared by local scanners, combined iCloud history, and the usage trend.
/// `previousDays` excludes today: 29 means today plus the previous 29 calendar days, the 30 days
/// "Last 30 Days" and Usage Trend show (owner decision; Cursor downloads the same 30 days).
enum UsageHistoryWindow {
    static let previousDays = 29

    static func days(through now: Date, calendar: Calendar = .current) -> [(date: Date, key: String)] {
        let today = calendar.startOfDay(for: now)
        return (0...previousDays).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return (date, DailyUsageAccumulator.dayKey(from: date, calendar: calendar))
        }
    }

    static func dayKeys(through now: Date, calendar: Calendar = .current) -> Set<String> {
        Set(days(through: now, calendar: calendar).map(\.key))
    }
}

/// Token/cost totals for one model before a period collapses it into a spend row. Costs stay unrounded
/// here; `SpendTileMapper` snaps them to cents once for the displayed Today / Yesterday / Last 30 Days
/// breakdown, matching the spend-row totals.
///
/// `variants` carries the raw slugs folded into this entry when a provider groups by base model —
/// Cursor's thinking-effort/fast model slugs (`claude-opus-4-8-thinking-max` under `claude-opus-4-8`) —
/// and the models rolled into the `Other` row. Nil when the entry is exactly one raw model (the log
/// scanners' entries), so the hover panel knows there is no finer breakdown to offer.
struct ModelUsageEntry: Hashable, Sendable, Codable {
    static let unattributedModelName = "Unattributed"
    static let otherModelName = "Other"

    var model: String
    var totalTokens: Int
    var costUSD: Double?
    var variants: [ModelUsageVariant]? = nil
}

/// One raw slug inside a grouped `ModelUsageEntry` — the "per thinking effort" line of the hover
/// panel's row tooltip.
struct ModelUsageVariant: Hashable, Sendable, Codable {
    var model: String
    var totalTokens: Int
    var costUSD: Double?
}

struct DailyModelUsageEntry: Hashable, Sendable, Codable {
    var date: String
    var models: [ModelUsageEntry]
}

struct ModelUsageSeries: Hashable, Sendable, Codable {
    var daily: [DailyModelUsageEntry]
}

/// The presentation-free daily history retained on a provider snapshot. The same normalized values
/// feed the local spend rows and, when explicitly classified as machine-local by the provider's
/// descriptor, the private iCloud sync file.
struct ProviderUsageHistory: Hashable, Sendable, Codable {
    /// Nil for complete scans and older snapshots. A subset of local logs could not be read.
    var hasReadFailures: Bool?
    var series: DailyUsageSeries
    var modelUsage: ModelUsageSeries?
    var unknownModelsByDay: [String: Set<String>]
    /// Optional for compatibility with histories saved before fallback estimation existed.
    var fallbackPricingModelsByDay: [String: Set<String>]?

    init(
        series: DailyUsageSeries,
        modelUsage: ModelUsageSeries? = nil,
        unknownModelsByDay: [String: Set<String>] = [:],
        fallbackPricingModelsByDay: [String: Set<String>]? = nil
    ) {
        self.series = series
        self.modelUsage = modelUsage
        self.unknownModelsByDay = unknownModelsByDay
        self.fallbackPricingModelsByDay = fallbackPricingModelsByDay
    }
}

/// A period-scoped, UI-ready breakdown attached to the same `.values` line as the spend row it explains.
/// The header total mirrors that row's values; individual model costs are rounded at this display boundary.
struct ModelUsageBreakdown: Hashable, Sendable, Codable {
    var totalTokens: Int
    var totalCostUSD: Double?
    var models: [ModelUsageEntry]
    var sourceNote: String
}

/// Native scanners already produce the normalized history retained by the snapshot.
typealias LogUsageScan = ProviderUsageHistory

/// The inputs that must still match before restoring a prior local estimate. An unreadable home
/// can keep its own last reading. A confirmed transfer or a newly owned home changes the scope.
struct UsageHistoryContext: Codable, Hashable, Sendable {
    let source: String
    let fallbackModel: String?
    let ownedHomes: Set<String>
    let unresolvedHomes: Set<String>
    /// Nil with a fallback model means its rates could not be resolved before the deadline.
    var fallbackPricing: FallbackPricing?

    enum FallbackPricing: Codable, Hashable, Sendable {
        case unavailable
        case available(ModelRates)
    }

    func canReuse(_ previous: Self) -> Bool {
        // Unresolved rates don't prove a price change. Known rates, or a known absence, must match.
        source == previous.source && fallbackModel == previous.fallbackModel
            && (fallbackPricing == nil || fallbackPricing == previous.fallbackPricing)
            && ownedHomes.isSubset(of: previous.ownedHomes)
            && previous.ownedHomes.isSubset(of: ownedHomes.union(unresolvedHomes))
    }
}
