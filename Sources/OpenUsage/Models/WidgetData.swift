import Foundation

/// Everything a tile needs to render one metric.
///
/// A metric with a `limit` has a beginning and an end, so it renders as a capsule meter row.
/// Without a `limit` it's an unbounded amount → a single right-aligned text line.
struct WidgetData: Hashable, Sendable {
    /// Hover note for locally-estimated spend tiles (Codex/Claude/Grok Today / Yesterday / Last 30
    /// Days), whose dollars are imputed from token counts rather than billed.
    static let localEstimateNote = "Estimated locally, so it may be off"
    /// Hover note for Cursor spend tiles, whose spend comes from Cursor's usage-history export.
    static let cursorUsageHistoryNote = "From your Grok Build usage history."
    /// Headline shown on a placed tile with no real backing metric (em dash, U+2014).
    static let noDataHeadline = "—"
    /// Subtitle shown on a placed tile with no real backing metric. Copy is intentionally exact.
    static let noDataSubtitle = "No data"

    var title: String          // "Claude 5h", "Cursor credits"
    let icon: IconSource
    let kind: MetricKind
    let used: Double
    var limit: Double?         // nil => unbounded (number tile); cleared when a .values line resolves
    var countSuffix: String?   // e.g. "credits", "requests"
    var valuePrefix: String?   // e.g. "~" for forecasts
    var displayMode: WidgetDisplayMode = .used
    /// Global relative/absolute reset display, stamped by `WidgetDataStore` (like `displayMode`).
    var resetDisplayMode: ResetDisplayMode = .relative
    /// Global "always show pacing" opt-in, stamped by `WidgetDataStore` (like `displayMode`). When on,
    /// the blue/healthy row also shows the even-pace tick and its projection copy. Yellow and red rows
    /// always show the tick when a reset window exists; this toggle only adds it on blue.
    var alwaysShowPacing: Bool = false
    var resetsAt: Date?
    /// Zero or more future expiry instants surfaced in the row's hover tooltip (Codex rate-limit-reset
    /// credits — one entry per still-available credit). Empty for every other row. Kept as raw `Date`s so
    /// the tooltip formats live and follows the global relative/absolute mode (see `expiryTooltip`).
    var expiriesAt: [Date] = []
    /// What each of `expiriesAt`'s resets refills, when the provider says. Empty for every other row.
    var resetNames: [ResetName] = []
    /// Descriptor opt-in marking this as the Codex rate-limit-reset-credits row. When set, the value
    /// column reveals the resets popover on hover (a timeline of each credit's expiry, or an empty
    /// state when none are available) and lights up like the spend rows — so it stays reachable even
    /// at "0 available", where `expiriesAt` is empty. Off for every other row.
    var showsResetExpiries: Bool = false
    /// Fork: cards leave this row out while it reads zero (Rate Limit Resets, Codex's Extra Usage).
    var hidesRowAtZero: Bool = false
    /// Names of models this period's spend used that have no known price. Their usage is excluded
    /// unless a fallback estimate is enabled; either way the missing-price warning stays visible.
    /// Drives the label warning triangle and its hover list. Empty for every other row.
    var unknownModels: [String] = []
    /// Period-scoped model spend/tokens for the Today / Yesterday / Last 30 Days hover popover. Nil for
    /// non-spend rows and for periods where the provider has no model-level data.
    var modelBreakdown: ModelUsageBreakdown?
    var periodDurationMs: Int?
    var valueTextOverride: String?
    var subtitleOverride: String?
    /// The currency of a bounded `.dollars` meter billed in something other than USD. `nil` means USD.
    var currencyCode: String?
    /// Fork: optional dollar equivalent alongside a percent meter (e.g. Copilot Credits → `23% · $4.37`).
    struct DollarEquivalent: Hashable, Sendable {
        var used: Double
        var limit: Double
    }
    var secondaryDollars: DollarEquivalent?
    var limitNoun: String?     // word after a dollar limit, e.g. "$100 limit" (defaults to "limit")
    /// Fixed trailing word for an unbounded row, e.g. "left" for an extra balance or "spent" for a
    /// spend estimate. When set it replaces the global left/used mode word.
    var unboundedValueWord: String?
    /// Optional source/disclaimer note for locally-estimated tiles. Rendered on the value-side hover,
    /// not beside the left label, so labels stay inert.
    var infoNote: String?
    /// Optional source note for value rows such as Cursor spend history.
    var valueTooltipNote: String?
    /// False when no real provider metric backs this tile. The view then shows a "No data" state
    /// instead of the descriptor's placeholder template numbers. True for real data and direct fixtures.
    var hasData: Bool = true
    /// Fork: the data of the descriptor's companions with data this refresh, drawn in the same row
    /// (an extra bar under the first, and an extra reading under its reading).
    var companions: [WidgetData] = []
    /// Raw numbers for an unbounded `.values` row (empty for meters). The view
    /// formats these at render time instead of reading a baked string — see `unboundedDetail`.
    var values: [MetricValue] = []
    /// Which of `values` this widget renders — cost-only, tokens-only, or the combined `.all`. Set by
    /// the descriptor factory, so one provider row can back several tiles and the mapper stays oblivious.
    var selection: ValueSelection = .all
    /// True only for the Today / Yesterday / Last 30 Days spend tiles, where the row's values accumulate
    /// over a time window so an all-zero reading means "nothing was used." Balance/availability rows
    /// (Codex Rate Limit Resets, an exhausted Extra Usage credit) read zero when *depleted*, not idle, so
    /// they leave this false and never get the "No usage in this period" note. Set by the spend-tile
    /// factory; rides the descriptor sample through `WidgetDataStore.resolve`.
    var isUsagePeriod: Bool = false
    /// A tray-only unit word appended after this tile's menu-bar value for an unbounded count (e.g. Codex
    /// Rate Limit Resets → "2 resets"). Set by the descriptor, so renaming the tile can't silently drop
    /// the suffix — replaces matching on the tile's title. `nil` for tiles that show the bare value.
    var traySuffix: String?
    /// Session-window meters (Claude/OpenCode rolling 5-hour pools, Antigravity's pools) that show
    /// no reset while the window hasn't begun (fork: the original writes "Not started") —
    /// the value names the signal that detects that state,
    /// because the providers report fresh windows differently (see `SessionStartSignal`). Set by those
    /// descriptors and carried through `WidgetDataStore.resolve`, so the treatment is a descriptor
    /// opt-in rather than a hardcoded widget-ID list in the model. `nil` for every other row.
    var sessionStartSignal: SessionStartSignal?
    /// Fork: the meter shows no reset time while it reads zero. Codex starts a window on first use and
    /// until then reports a reset a full window away from now, so the time moves with every refresh.
    var hidesResetAtZero: Bool = false

    /// How a session-window meter tells a not-yet-started window from an in-flight one.
    enum SessionStartSignal: Hashable {
        /// Antigravity supplies reset dates for untouched windows. Only exact zero usage marks them fresh.
        case zeroUsage
        /// A missing reset date is the fresh signal: by the time a row carries one, a reset instant
        /// means the window started. Claude's five-hour block is created by the first message, so it
        /// simply reports no `resets_at` until then; OpenCode does report a placeholder for an untouched
        /// window, which `OpenCodeUsageMapper` drops at capture time. Zero usage is NOT trusted here:
        /// both APIs report utilization in whole percents, so an in-flight window under 1% also reads
        /// 0 (#1160) — the reset date is what tells the two apart.
        case missingResetDate
    }
    /// Per-day points for a Usage Trend row (empty for every other tile). Set true `isChart` flags the
    /// row so the view draws the sparkline instead of the value layout; `chartNote` is the source line
    /// shown on hover (e.g. "From your Claude usage history (estimated)").
    var isChart: Bool = false
    var chartPoints: [MetricChartPoint] = []
    var chartNote: String?

    var isBounded: Bool { limit != nil }

    var hasModelBreakdown: Bool {
        hasData && isUsagePeriod && !(modelBreakdown?.models.isEmpty ?? true)
    }

    /// `values` projected through `selection` — exactly what this tile shows.
    var selectedValues: [MetricValue] { selection.apply(to: values) }

    var displayedValue: Double {
        guard displayMode == .remaining, let limit else { return used }
        return max(0, limit - used)
    }

    /// Ring fill 0...1. Uses the same rounded value the headline shows, so the ring and the number
    /// never disagree — a value that reads "0%" draws an empty ring instead of a tiny sliver.
    /// Display-mode-dependent: `remaining/limit` when the meter shows "remaining", `used/limit` when
    /// it shows "used". Use `remainingFraction` when the value must mean "remaining" regardless of
    /// display mode (e.g. quota notifications' under-10% check).
    var fraction: Double {
        guard let limit, limit > 0 else { return 0 }
        return min(max(roundedDisplayValue / limit, 0), 1)
    }

    /// Remaining share of the limit, 0...1, independent of the used/remaining display mode. Quota
    /// notifications use this for the "under 10% remaining" rule so the alert always reflects actual
    /// remaining, whether the headline shows used or remaining.
    var remainingFraction: Double {
        guard let limit, limit > 0 else { return 0 }
        return min(max((limit - used) / limit, 0), 1)
    }

    /// Severity bands for the meter fill color (see `MeterState.severity`).
    enum MeterSeverity: Hashable {
        case normal, warning, critical
    }

    /// The meter's full visual state, derived once (`meterState(now:)`) so the bar color, the
    /// tick (`paceTick(for:)`), and the label-line warning copy can never contradict each other.
    /// Precedence, highest first: no data → spent → live pace verdict → absolute level bands.
    enum MeterState: Hashable {
        /// No real metric backs the tile — gray, empty track, no copy.
        case noData
        /// Spent to nothing the user can see: a real zero, or a remainder so small it rounds to
        /// "0" at the headline's precision ("0% left", "$0.00", "0 credits"). Red, flame + "Limit
        /// reached". Outranks the pace verdict — a visibly empty bar is never a calmer color.
        case spent
        /// Projected to run out before the reset, or to land right at the limit with no cushion to
        /// speak of. Red, flame + the run-out time ("Limit in 3h 45m"). `eta` is `nil` at the float
        /// edge where the run-out lands essentially at the reset, and whenever the projected cushion
        /// rounds to 0%
        /// (≤ limit, so there's no run-out time) — in both cases the flame shows alone rather than a
        /// misleading "0s" or a "~0% spare" amber bar. `projectedFraction` (projected end-of-period
        /// usage ÷ limit) backs the tooltip's overage / "lands at the limit" copy.
        case runningOut(eta: String?, projectedFraction: Double)
        /// Projected to land inside the last 10% — cutting it close — but still with a cushion of at
        /// least 1%. (A cushion that rounds to 0% promotes to `runningOut` instead, so amber never
        /// shows "~0% spare".) Amber, a "~N% spare" note. `projectedFraction` backs the tooltip's
        /// "% used at reset" copy.
        case closeToLimit(spare: String, projectedFraction: Double)
        /// On course to finish with ≥10% to spare. Blue. By default it carries no decoration; when
        /// "always show pacing" is on it surfaces the projection copy ("~N% left at reset").
        /// `projectedFraction` backs the tooltip's "% left at reset" cushion copy.
        case healthy(projectedFraction: Double)
        /// No reset window to pace against: color from absolute level bands on the share used, no copy.
        case level(MeterSeverity)

        /// Bar fill severity, or `nil` for `noData` (the track stays gray).
        var severity: MeterSeverity? {
            switch self {
            case .noData: return nil
            case .spent, .runningOut: return .critical
            case .closeToLimit: return .warning
            case .healthy: return .normal
            case .level(let severity): return severity
            }
        }

        /// Hover-tooltip detail shared by the bar, the spare note, and the flame: a short numeric
        /// projection of where pace lands at reset, adding the one figure the row doesn't already
        /// show. Blue → the projected cushion ("~35% left at reset"); amber → projected usage
        /// ("~92% used at reset"), the complement of the visible "~N% spare"; red → the overage
        /// ("~12% over limit at reset"), or "~100% used at reset" when projected to land right at
        /// the limit (the promoted-onTrack case, ≤ limit, so there's no overage). `nil` where there's
        /// no pace story (no data, or a plain absolute-band level); terminal "Limit reached" when spent.
        var tooltip: String? {
            switch self {
            case .noData, .level: return nil
            case .spent: return "Limit reached"
            case .healthy(let projectedFraction):
                let left = Int(((1 - projectedFraction) * 100).rounded())
                return "~\(left)% left at reset"
            case .closeToLimit(_, let projectedFraction):
                let used = Int((projectedFraction * 100).rounded())
                return "~\(used)% used at reset"
            case .runningOut(_, let projectedFraction):
                guard projectedFraction > 1 else { return "~100% used at reset" }
                // Floored to 1% so a bar projected even slightly over never reads "~0% over limit".
                let over = max(1, Int(((projectedFraction - 1) * 100).rounded()))
                return "~\(over)% over limit at reset"
            }
        }

    }

    /// `displayedValue` rounded the same way `format(_:)` rounds it for the headline text.
    private var roundedDisplayValue: Double {
        roundedAtDisplayPrecision(displayedValue)
    }

    /// Rounds a value to the precision this kind shows in the headline — whole percent, one-decimal
    /// count, or cents — so the meter geometry and the spent check never disagree with the printed
    /// number. (A value that reads "0%" must register as zero, not a hairline sliver.)
    func roundedAtDisplayPrecision(_ value: Double) -> Double {
        switch kind {
        case .percent: return value.rounded()
        case .count: return (value * 10).rounded() / 10
        case .dollars: return (value * 100).rounded() / 100
        }
    }

    /// True for a zero-usage period — has data, but every selected value is zero (a row reading
    /// "$0.00 · 0 tokens"). Distinct from "no data" and from small non-zero usage, so the row can show
    /// a "no usage" note rather than a figures reveal.
    var isZeroUsage: Bool {
        guard hasData else { return false }
        let selected = selectedValues
        return !selected.isEmpty && selected.allSatisfy { $0.number == 0 }
    }

}

extension WidgetData {
    /// The neighbor-aware condensing rule, in one place: within a single run of rows (a run never spans
    /// the expand caret — callers segment at that boundary and scan each segment separately), the offsets
    /// of text-only rows that sit directly under another text-only row. A text-only row has no meter fill
    /// (`!isBounded`); a run of them (Today / Yesterday / Last 30 Days) pulls up into one cluster. The
    /// dashboard maps these offsets back to descriptor IDs; the share-card export maps them to flat indices.
    static func condensedTextRowOffsets(in rows: [WidgetData]) -> Set<Int> {
        var offsets = Set<Int>()
        for index in rows.indices.dropFirst() where !rows[index - 1].isBounded && !rows[index].isBounded {
            offsets.insert(index)
        }
        return offsets
    }
}
