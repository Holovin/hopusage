import Foundation

/// Fork: turns the Anthropic Cost and Messages Usage reports into the Claude card's API Usage row and its
/// per-model hover breakdown.
enum ClaudeAPIUsageMapper {
    static let label = "API Usage"
    /// Models shown by name in the breakdown before the rest fold into "Other", like the model lists.
    static let namedModelCap = 5

    /// One model's totals for the period. `model` is the API model id ("claude-opus-5-5"), or the cost
    /// description for spend that isn't tied to a model ("Code Execution Usage").
    struct ModelUsage: Equatable {
        var model: String
        var costUSD: Double
        var tokens: Int
    }

    /// Dollars per model across every cost bucket. Anthropic reports `amount` as a decimal string in
    /// cents ("123.45" is $1.23), so it's divided by 100.
    static func costsByModel(_ buckets: [[String: Any]]) -> [String: Double] {
        var totals: [String: Double] = [:]
        for result in results(buckets) {
            guard let cents = ProviderParse.number(result["amount"]) else { continue }
            if let currency = result["currency"] as? String, currency != "USD" {
                AppLog.warn(LogTag.plugin("anthropic-api"), "skipped a cost result in \(currency)")
                continue
            }
            totals[costKey(result), default: 0] += cents / 100
        }
        return totals
    }

    /// Input (uncached, cache writes, cache reads) + output tokens per model across every usage bucket.
    static func tokensByModel(_ buckets: [[String: Any]]) -> [String: Int] {
        var totals: [String: Int] = [:]
        for result in results(buckets) {
            let cacheCreation = result["cache_creation"] as? [String: Any]
            let counters = [
                result["uncached_input_tokens"], result["cache_read_input_tokens"], result["output_tokens"],
                cacheCreation?["ephemeral_1h_input_tokens"], cacheCreation?["ephemeral_5m_input_tokens"]
            ].map { $0.flatMap(ProviderParse.counter) ?? 0 }
            let model = (result["model"] as? String) ?? ""
            totals[model] = counters.reduce(totals[model] ?? 0) { $0.addingSaturated($1) }
        }
        return totals
    }

    /// Models ranked by cost (then tokens).
    static func models(costs: [String: Double], tokens: [String: Int]) -> [ModelUsage] {
        Set(costs.keys).union(tokens.keys)
            .map { key in
                ModelUsage(
                    model: key.isEmpty ? ModelUsageEntry.unattributedModelName : key,
                    costUSD: costs[key] ?? 0,
                    tokens: tokens[key] ?? 0
                )
            }
            .filter { $0.costUSD != 0 || $0.tokens != 0 }
            .sorted { lhs, rhs in
                if lhs.costUSD != rhs.costUSD { return lhs.costUSD > rhs.costUSD }
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                return lhs.model < rhs.model
            }
    }

    /// The API Usage row: billed dollars, plus tokens when the usage report answered, with the per-model
    /// breakdown on hover. Dollars come from Anthropic's own cost report, so they aren't estimated.
    /// Fork: the OpenCode card's API Usage row reuses it with its own `sourceNote`.
    static func usageLine(
        models: [ModelUsage], includesTokens: Bool, periodStart: Date, sourceNote: String? = nil
    ) -> MetricLine {
        let totalCost = max(0, models.reduce(0) { $0 + $1.costUSD })
        let totalTokens = models.reduce(0) { $0.addingSaturated($1.tokens) }

        var values = [MetricValue(number: totalCost, kind: .dollars)]
        if includesTokens {
            values.append(MetricValue(number: Double(totalTokens), kind: .count, label: "tokens"))
        }

        var entries = models.prefix(namedModelCap).map {
            ModelUsageEntry(model: $0.model, totalTokens: $0.tokens, costUSD: $0.costUSD)
        }
        let rest = models.dropFirst(namedModelCap)
        if !rest.isEmpty {
            entries.append(ModelUsageEntry(
                model: ModelUsageEntry.otherModelName,
                totalTokens: rest.reduce(0) { $0.addingSaturated($1.tokens) },
                costUSD: rest.reduce(0) { $0 + $1.costUSD },
                variants: rest.map { ModelUsageVariant(model: $0.model, totalTokens: $0.tokens, costUSD: $0.costUSD) }
            ))
        }
        let breakdown = entries.isEmpty ? nil : ModelUsageBreakdown(
            totalTokens: totalTokens,
            totalCostUSD: totalCost,
            models: entries,
            sourceNote: sourceNote ?? "From the Anthropic Cost API since \(OpenAIAPIUsageMapper.periodLabel(periodStart))"
        )
        return .values(label: label, values: values, modelBreakdown: breakdown)
    }

    private static func results(_ buckets: [[String: Any]]) -> [[String: Any]] {
        buckets.flatMap { ($0["results"] as? [[String: Any]]) ?? [] }
    }

    /// The model a cost row belongs to; spend without one (code execution, web search) keeps its
    /// description, so it isn't lumped in with unattributed token spend.
    private static func costKey(_ result: [String: Any]) -> String {
        if let model = result["model"] as? String, !model.isEmpty { return model }
        if let description = result["description"] as? String, !description.isEmpty { return description }
        return ""
    }
}
