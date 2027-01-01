import Foundation

/// Accumulates priced per-day usage — tokens, cost, and the per-model breakdown — then assembles a
/// `LogUsageScan`. Shared by the log scanners (Claude, Codex, Grok) so the "accumulate then assemble"
/// tail lives in one place instead of a byte-identical copy per provider; each scanner keeps only its
/// format-specific parse/pricing loop.
///
/// Days are keyed by the shared local-calendar `dayKey`, matching `SpendTileMapper`'s Today / Yesterday
/// lookup — the day-key contract is one function, not five copies (drift here is the class of bug behind
/// the ccusage false-zero fix). Only priced rows are added (every scanner skips unpriceable rows before
/// counting), so every counted day carries a real cost; unpriceable models are tracked separately for
/// the tile's warning triangle.
struct DailyUsageAccumulator {
    private var tokensByDay: [String: Int] = [:]
    private var costByDay: [String: Double] = [:]
    private var unknownModelsByDay: [String: Set<String>] = [:]
    private var modelsByDay: [String: [String: ModelAccumulator]] = [:]
    private var fallbackPricingModelsByDay: [String: Set<String>] = [:]

    /// A local day seen before; `end` is exclusive. `key` is nil when it may differ within the day, so
    /// each record there needs its own.
    private struct KnownDay {
        var start: Date
        var end: Date
        var key: String?
    }

    /// Taken once per scan, so a new time zone or calendar applies from the next scan.
    private let calendar: Calendar
    private var knownDays: [KnownDay] = []
    private var lastKnownDay: KnownDay?

    init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    /// Local calendar day as `yyyy-MM-dd`. The single day-key contract shared by the accumulator,
    /// `SpendTileMapper`, and the Cursor usage-history aggregation. `calendar` is injectable for tests; production
    /// uses `.current`.
    static func dayKey(from date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    /// The same key as the static `dayKey`, computed once per ordinary day instead of once per record: a
    /// scan holds tens of thousands of records on a few dozen days.
    mutating func dayKey(from date: Date) -> String {
        if let day = knownDay(containing: date), let key = day.key { return key }
        return Self.dayKey(from: date, calendar: calendar)
    }

    private mutating func knownDay(containing date: Date) -> KnownDay? {
        if let day = lastKnownDay, date >= day.start, date < day.end { return day }
        if let day = knownDays.first(where: { date >= $0.start && date < $0.end }) {
            lastKnownDay = day
            return day
        }
        guard let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
        // The last millisecond is left out because just before a skipped midnight Calendar can already
        // report the next day.
        var day = KnownDay(start: interval.start, end: interval.end.addingTimeInterval(-0.001))
        // `date` may lie outside (the second half of a split day); the interval says nothing about it then.
        guard date >= day.start, date < day.end else { return nil }
        // Only plain 24-hour days get a key. A clock change can split a day in two (Newfoundland's ran
        // from 00:01 back to 23:01), so no single interval describes it. The astronomical Islamic calendar
        // can start a month during a day, so both ends must agree.
        if interval.duration == 86_400 {
            let key = Self.dayKey(from: day.start, calendar: calendar)
            if Self.dayKey(from: day.end, calendar: calendar) == key { day.key = key }
        }
        knownDays.append(day)
        lastKnownDay = day
        return day
    }

    /// Add a priced row's tokens + cost, attributed to `model` on `day`.
    mutating func add(day: String, tokens: Int, cost: Double, model: String, fallbackPricingModel: String? = nil) {
        tokensByDay[day] = (tokensByDay[day] ?? 0).addingSaturated(tokens)
        costByDay[day, default: 0] += cost
        modelsByDay[day, default: [:]][model, default: ModelAccumulator()].add(tokens: tokens, costUSD: cost)
        if let fallbackPricingModel { fallbackPricingModelsByDay[day, default: []].insert(fallbackPricingModel) }
    }

    /// Merge already-built scans (a provider's native log scan plus its pi slice) into one, by replaying
    /// each scan's per-model daily usage through a fresh accumulator so the combined `series`,
    /// `modelUsage`, and unknown-model set stay consistent. Every input must be accumulator-built (its
    /// `series` derived from the same per-model maps), which the native and pi scanners guarantee. Nil
    /// inputs are skipped; returns nil when they are all nil (the provider then folds in nothing).
    static func merged(_ scans: [LogUsageScan?]) -> LogUsageScan? {
        let present = scans.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        if present.count == 1, var scan = present.first, let days = scan.modelUsage?.daily,
           days.count == scan.series.daily.count {
            // A built scan is already sorted and grouped. Preserve the merge's exact floating-point
            // addition order (by model, not request) without building and sorting a second set of maps.
            for (index, day) in days.enumerated() where day.models.count > 1 {
                scan.series.daily[index].costUSD = day.models.reduce(0.0) { $0 + ($1.costUSD ?? 0) }
            }
            return scan
        }
        var accumulator = DailyUsageAccumulator()
        for scan in present {
            for (day, models) in scan.fallbackPricingModelsByDay ?? [:] {
                accumulator.fallbackPricingModelsByDay[day, default: []].formUnion(models)
            }
            for day in scan.modelUsage?.daily ?? [] {
                for model in day.models {
                    // Skip cost-unknown entries rather than treating nil as $0 — their unknown-model
                    // metadata is already carried through via unknownModelsByDay below.
                    guard let cost = model.costUSD else { continue }
                    accumulator.add(day: day.date, tokens: model.totalTokens, cost: cost, model: model.model)
                }
            }
            for (day, models) in scan.unknownModelsByDay {
                for model in models {
                    accumulator.addUnknownModel(day: day, model: model)
                }
            }
        }
        var merged = accumulator.build()
        if present.contains(where: { $0.hasReadFailures == true }) { merged.hasReadFailures = true }
        return merged
    }

    /// Note a model with no known price that carried tokens. The warning remains even when an
    /// explicitly selected reference lets the caller include a fallback estimate in the totals.
    mutating func addUnknownModel(day: String, model: String) {
        unknownModelsByDay[day, default: []].insert(model)
    }

    /// Assemble the scan: per-day tokens/cost (days sorted newest-first), the per-day model breakdown,
    /// and the unknown-model set. Every counted day is priced, so its `costUSD` is always the real total.
    func build() -> LogUsageScan {
        let days = tokensByDay.keys.sorted(by: >).map { day in
            DailyUsageEntry(date: day, totalTokens: tokensByDay[day] ?? 0, costUSD: costByDay[day] ?? 0)
        }
        let modelUsage = ModelUsageSeries(daily: modelsByDay.keys.sorted(by: >).map { day in
            DailyModelUsageEntry(
                date: day,
                // Sorted by name so identical scans compare equal; dictionary order differs per instance.
                models: modelsByDay[day, default: [:]].sorted { $0.key < $1.key }
                    .map { model, accumulator in accumulator.entry(model: model) }
            )
        })
        return LogUsageScan(
            series: DailyUsageSeries(daily: days),
            modelUsage: modelUsage,
            unknownModelsByDay: unknownModelsByDay,
            fallbackPricingModelsByDay: fallbackPricingModelsByDay.isEmpty ? nil : fallbackPricingModelsByDay
        )
    }

    private struct ModelAccumulator {
        var tokens = 0
        var costUSD: Double?

        mutating func add(tokens: Int, costUSD: Double?) {
            self.tokens = self.tokens.addingSaturated(tokens)
            if let costUSD {
                self.costUSD = (self.costUSD ?? 0) + costUSD
            }
        }

        func entry(model: String) -> ModelUsageEntry {
            ModelUsageEntry(model: model, totalTokens: tokens, costUSD: costUSD)
        }
    }
}
