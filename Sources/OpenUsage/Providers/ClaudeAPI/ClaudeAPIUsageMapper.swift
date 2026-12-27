import Foundation

/// Fork: turns the Anthropic Cost and Messages Usage reports into the Claude card's API Usage row and its
/// per-model hover breakdown.
enum ClaudeAPIUsageMapper {
    static let label = "API Usage"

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

    /// The API Usage row: billed dollars, plus tokens when the usage report answered, with the per-model
    /// breakdown on hover.
    static func usageLine(models: [BilledUsageItem], includesTokens: Bool, periodStart: Date) -> MetricLine {
        let row = BilledUsage.row(
            models, includesTokens: includesTokens,
            sourceNote: "From the Anthropic Cost API since \(OpenAIAPIUsageMapper.periodLabel(periodStart))")
        return .values(label: label, values: row.values, modelBreakdown: row.breakdown)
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
