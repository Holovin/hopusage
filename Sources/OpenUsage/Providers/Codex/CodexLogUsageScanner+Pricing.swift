import Foundation

/// Event pricing stays separate from parsing: changing a preference reuses cached token events.
/// Known rates always win; only unresolved, named events can use an explicitly selected reference.
/// Unpriced usage remains excluded and warned about when no usable reference is selected.
extension CodexLogUsageScanner {
    // MARK: - Aggregation

    private struct EventKey: Hashable {
        var timestamp: Date
        var model: String
        var pricingModel: String?
        var input: Int
        var cached: Int
        var output: Int
        var reasoning: Int
        var total: Int
    }

    static func aggregate(
        events: some Sequence<Event>, since: Date, pricing: ModelPricing, fallbackModel: String? = nil
    ) -> LogUsageScan {
        var rates = CodexUsagePricing.ScanRates(pricing: pricing, fallbackModel: fallbackModel)
        if fallbackModel != nil && !rates.hasFallback {
            AppLog.warn(LogTag.plugin("codex"), "Selected fallback pricing is unavailable; unpriced usage remains excluded.")
        }
        var seen: Set<EventKey> = []
        var accumulator = DailyUsageAccumulator()

        for event in events where event.timestamp >= since {
            let key = EventKey(
                timestamp: event.timestamp, model: event.model, pricingModel: event.pricingModel, input: event.input,
                cached: event.cached, output: event.output, reasoning: event.reasoning, total: event.total
            )
            guard seen.insert(key).inserted else { continue }

            let day = accumulator.dayKey(from: event.timestamp)
            // One trimmed slug for pricing, the unknown-model warning, and the breakdown key alike —
            // diverging spellings would let the warning triangle and the hover panel disagree.
            let trimmedModel = event.model.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

            guard let model = trimmedModel else {
                continue
            }
            // Date-aware auto-review pricing also handles caches with a paid or absent pricing model.
            let pricingModel = model == CodexUsagePricing.autoReviewModel ? model : event.pricingModel ?? model
            let quote = rates.quote(for: pricingModel, at: event.timestamp)
            if quote.unknown, event.total > 0 { accumulator.addUnknownModel(day: day, model: model) }
            guard let eventCost = quote.cost(
                event.tokens, at: event.timestamp, fast: event.isFast, ultrafast: event.isUltrafast
            ) else { continue }
            accumulator.add(
                day: day, tokens: event.total, cost: eventCost, model: model,
                fallbackPricingModel: quote.fallbackModel
            )
        }

        return accumulator.build()
    }

    /// Native rollout events count cached tokens inside `input`; the shared estimator takes disjoint
    /// buckets, so the cached portion is subtracted here rather than in `CodexUsagePricing`.
    static func cost(
        rates: ModelRates, event: Event, model: String, fastTier: Bool, ultrafastTier: Bool = false
    ) -> Double {
        CodexUsagePricing.cost(
            rates: rates,
            tokens: event.tokens,
            model: model,
            fastTier: fastTier,
            ultrafastTier: ultrafastTier,
            at: event.timestamp
        )
    }
}

private extension CodexLogUsageScanner.Event {
    var tokens: TokenBreakdown {
        TokenBreakdown(input: max(0, input - cached), cacheRead: cached, output: output)
    }
}
