import Foundation

/// Codex-specific request pricing shared by native rollout logs and supplementary agents. The public
/// pricing catalogs provide base model rates, but Codex also has provider-specific long-context,
/// prompt-cache, and priority-tier rules that must be applied consistently regardless of which local
/// tool produced the request.
enum CodexUsagePricing {
    static let autoReviewModel = "codex-auto-review"
    /// The announcement establishes a calendar date, not a precise activation time. Use that UTC
    /// day's start, without making earlier estimates free: https://x.com/thsottiaux/status/2107368734981517634.
    static let autoReviewFreeSince = OpenUsageISO8601.date(from: "2026-10-06T00:00:00Z")!

    /// Preserve the dated model estimates used before auto-review became free.
    private static let autoReviewFallbacks: [(releasedOn: Date, model: String)] = [
        ("2026-07-09", "gpt-5.6-luna"),
        ("2026-04-23", "gpt-5.5"),
        ("2026-03-05", "gpt-5.4"),
        ("2026-02-05", "gpt-5.3-codex"),
        ("2025-12-11", "gpt-5.2-codex"),
        ("2025-11-13", "gpt-5.1-codex"),
        ("2025-09-15", "gpt-5-codex"),
        ("2025-08-07", "gpt-5")
    ].map { (OpenUsageISO8601.date(from: $0.0 + "T00:00:00Z")!, $0.1) }

    static func isFreeAutoReview(model: String, at timestamp: Date) -> Bool {
        model == autoReviewModel && timestamp >= autoReviewFreeSince
    }

    /// Also identifies a preparation-cache entry: auto-review's historical model or its free era.
    static func pricingModel(for model: String, at timestamp: Date) -> String {
        guard model == autoReviewModel, timestamp < autoReviewFreeSince else { return model }
        return autoReviewFallbacks.first(where: { timestamp >= $0.releasedOn })?.model ?? "gpt-5"
    }

    /// Codex pricing for one effective model and pricing era, resolved once so a scanner pricing
    /// thousands of requests does not re-walk the supplement's alias rules per row.
    struct Prepared: Sendable {
        /// Base rates with Codex's long-context, cache, and priority adjustments already applied.
        var rates: ModelRates
        var fastTier: Bool
    }

    /// The catalog lookup Codex layers its rules on. `rates` is nil when the model cannot be priced;
    /// the other fields stay meaningful so callers can still apply their own fallback-model handling.
    struct RateResolution {
        var rates: ModelRates?
        /// The unscaled base model whose name selects Codex's long-context and priority rules.
        var rateModel: String
        var isFastAlias: Bool
        /// The unscaled base entry existed, so the Codex multiplier can be applied to it exactly once.
        var hasBaseRates: Bool
    }

    /// Codex speed is a provider tier, not Cursor's `-fast` price variant. Resolve a fast alias through
    /// its unscaled base rates so the Codex multiplier applies once; if a fast-only model has no base
    /// entry, its already-scaled rate is retained and no second multiplier is applied.
    static func resolveRates(pricing: ModelPricing, model: String, at timestamp: Date) -> RateResolution {
        // Free requests keep their measured tokens and model name, without a catalog or paid fallback.
        if isFreeAutoReview(model: model, at: timestamp) {
            return RateResolution(
                rates: ModelRates(inputPerMillion: 0, outputPerMillion: 0,
                                  cacheWritePerMillion: 0, cacheReadPerMillion: 0),
                rateModel: model,
                isFastAlias: false,
                hasBaseRates: true
            )
        }
        let effectiveModel = pricingModel(for: model, at: timestamp)
        let canonicalModel = pricing.canonicalName(for: effectiveModel)
        let isFastAlias = canonicalModel.hasSuffix("-fast")
        let rateModel = isFastAlias ? String(canonicalModel.dropLast("-fast".count)) : canonicalModel
        let baseRates = pricing.resolve(model: rateModel)
        return RateResolution(
            rates: baseRates ?? pricing.resolve(model: effectiveModel),
            rateModel: rateModel,
            isFastAlias: isFastAlias,
            hasBaseRates: baseRates != nil
        )
    }

    /// One per source scan. The model key includes auto-review's pricing era, but not request size
    /// or service tier. These are applied per request so crossing a threshold never reuses a cost.
    struct ScanRates {
        private let pricing: ModelPricing
        private let fallback: (model: String, rates: ModelRates)?
        private(set) var models: [String: Quote] = [:]
        var hasFallback: Bool { fallback != nil }

        init(pricing: ModelPricing, fallbackModel: String? = nil) {
            self.pricing = pricing
            fallback = fallbackModel.flatMap { model in
                pricing.fallbackRates(model: model, providerID: "codex").map { (model, $0) }
            }
        }

        mutating func quote(for model: String, at timestamp: Date) -> Quote {
            let key = pricingModel(for: model, at: timestamp)
            if let cached = models[key] { return cached }
            let resolution = resolveRates(pricing: pricing, model: model, at: timestamp)
            let reference = resolution.rates == nil ? fallback : nil
            let rateModel = reference?.model ?? resolution.rateModel
            let canApplyTier = !resolution.isFastAlias || resolution.hasBaseRates || reference != nil
            let base = datedBaseModel(rateModel)
            let prepared = (resolution.rates ?? reference?.rates).map {
                Prepared(rates: adjusted($0, base: base), fastTier: resolution.isFastAlias && canApplyTier)
            }
            let quote = Quote(prepared: prepared, base: base, canApplyTier: canApplyTier,
                              fallbackModel: reference?.model)
            models[key] = quote
            return quote
        }
    }

    struct Quote {
        let prepared: Prepared?
        let base: String
        let canApplyTier: Bool
        let fallbackModel: String?
        var unknown: Bool { prepared == nil || fallbackModel != nil }

        func cost(_ tokens: TokenBreakdown, at timestamp: Date, fast: Bool = false, ultrafast: Bool = false) -> Double? {
            guard let prepared else { return nil }
            return requestCost(prepared, tokens: tokens, base: base, at: timestamp,
                               fast: canApplyTier && fast, ultrafast: canApplyTier && ultrafast)
        }
    }

    static func prepare(pricing: ModelPricing, model: String, at timestamp: Date) -> Prepared? {
        var table = ScanRates(pricing: pricing)
        return table.quote(for: model, at: timestamp).prepared
    }

    /// Prices an already normalized request. Unlike native Codex rollout events, `tokens.input` here
    /// is non-cached input; cache reads/writes are disjoint buckets in `TokenBreakdown`.
    static func estimatedCost(pricing: ModelPricing, model: String, tokens: TokenBreakdown, at timestamp: Date) -> Double? {
        guard let prepared = prepare(pricing: pricing, model: model, at: timestamp) else { return nil }
        return cost(prepared: prepared, tokens: tokens)
    }

    static func cost(prepared: Prepared, tokens: TokenBreakdown) -> Double {
        var pricedTokens = tokens
        pricedTokens.isFast = prepared.fastTier
        return prepared.rates.costDollars(for: pricedTokens)
    }

    /// One request with caller-supplied rates uses exactly the same tier logic as a scan.
    static func cost(
        rates: ModelRates, tokens: TokenBreakdown, model: String, fastTier: Bool, ultrafastTier: Bool = false,
        at timestamp: Date
    ) -> Double {
        let base = datedBaseModel(model)
        let prepared = Prepared(rates: adjusted(rates, base: base), fastTier: false)
        return requestCost(prepared, tokens: tokens, base: base, at: timestamp, fast: fastTier, ultrafast: ultrafastTier)
    }

    private static func requestCost(
        _ prepared: Prepared, tokens: TokenBreakdown, base: String, at timestamp: Date, fast: Bool, ultrafast: Bool
    ) -> Double {
        var request = prepared
        request.fastTier = request.fastTier || fast || ultrafast
        if ultrafast, let multiplier = ultrafastMultiplier(base: base, at: timestamp) {
            request.rates.fastMultiplier = multiplier
        }
        return cost(prepared: request, tokens: tokens)
    }

    /// GPT-6.2 Ultrafast is 3x through February 28, 2027 and 6x from March 1, 2027, Pacific time
    /// (developers.openai.com/api/docs/models/gpt-6.2-sol and gpt-6.2-astra).
    static let gpt62UltrafastSixTimesSince = OpenUsageISO8601.date(from: "2027-03-01T08:00:00Z")!

    static func ultrafastMultiplier(base: String, at timestamp: Date) -> Double? {
        switch base {
        // developers.openai.com/api/docs/models/gpt-6.1-sol: "Ultrafast mode prices are 6x Standard."
        case "gpt-6-astra", "gpt-6.1-sol": return 6
        case "gpt-6.2-sol", "gpt-6.2-astra": return timestamp < gpt62UltrafastSixTimesSince ? 3 : 6
        default: return nil
        }
    }

    /// Applies every model-derived Codex adjustment in one pass so the slug is normalized once.
    private static func adjusted(_ rates: ModelRates, base: String) -> ModelRates {
        var effective = rates
        if let longContext = longContextRates(base: base) {
            effective.inputAbove200kPerMillion = longContext.input
            effective.outputAbove200kPerMillion = longContext.output
            effective.cacheReadAbove200kPerMillion = longContext.cacheRead
            effective.longContextThresholdTokens = 272_000
        }
        // Either the model publishes no cache discount at all, or the catalog gave no explicit
        // cache-read rate. Both mean cached input is estimated at the full input rate.
        if hasNoCacheDiscount(base: base) || !rates.cacheReadIsExplicit {
            effective.cacheReadPerMillion = effective.inputPerMillion
            effective.cacheReadAbove200kPerMillion = effective.inputAbove200kPerMillion
        }
        effective.fastMultiplier = priorityMultiplier(base: base, rates: rates)
        return effective
    }

    static func priorityMultiplier(for model: String, rates: ModelRates) -> Double {
        priorityMultiplier(base: datedBaseModel(model), rates: rates)
    }

    private static func priorityMultiplier(base: String, rates: ModelRates) -> Double {
        switch base {
        case "gpt-5.5", "gpt-5.5-pro": return 2.5
        case "gpt-5.4", "gpt-5.4-pro",
             "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
             "gpt-6-astra", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna",
             "gpt-6.2-sol", "gpt-6.2-astra": return 2
        default: return rates.fastMultiplier == 1 ? 2 : rates.fastMultiplier
        }
    }

    private static func hasNoCacheDiscount(base: String) -> Bool {
        switch base {
        case "gpt-5.4-pro", "gpt-5.5-pro": return true
        default: return false
        }
    }

    private static func longContextRates(base: String) -> (input: Double, output: Double, cacheRead: Double)? {
        switch base {
        case "gpt-5.4": return (5, 22.5, 0.5)
        case "gpt-5.4-pro": return (60, 270, 60)
        case "gpt-5.5": return (10, 45, 1)
        case "gpt-5.5-pro": return (60, 270, 60)
        case "gpt-5.6-sol": return (8, 30, 0.8)
        case "gpt-5.6-terra": return (4, 18, 0.4)
        case "gpt-5.6-luna": return (0.4, 1.8, 0.04)
        // Above 272k: 2x input and cache, 1.5x output (developers.openai.com/api/docs/models/gpt-6-astra).
        case "gpt-6-astra": return (20, 75, 2)
        case "gpt-6.1-sol": return (4, 15, 0.2)
        case "gpt-6-sol": return (4, 15, 0.4)
        case "gpt-6-luna": return (0.2, 0.75, 0.02)
        case "gpt-6.2-sol": return (4, 15, 0.2)
        case "gpt-6.2-astra": return (16, 60, 0.8)
        default: return nil
        }
    }

    /// Strips a trailing `-YYYY-MM-DD` or `-YYYYMMDD` snapshot suffix. Runs for every priced request,
    /// so it inspects characters directly instead of compiling a regex per call.
    static func datedBaseModel(_ model: String) -> String {
        // "-YYYY-MM-DD" then "-YYYYMMDD"; "d" marks a digit, "-" a literal dash.
        for pattern in ["-dddd-dd-dd", "-dddddddd"] where model.count > pattern.count {
            let suffix = model.suffix(pattern.count)
            let matches = zip(suffix, pattern).allSatisfy { character, token in
                token == "d" ? character.isNumber : character == token
            }
            if matches { return String(model.dropLast(pattern.count)) }
        }
        return model
    }
}
