import Foundation

/// Fork: one project's or model's billed totals, under the name the breakdown shows.
struct BilledUsageItem: Equatable, Sendable {
    var name: String
    var costUSD: Double
    var tokens: Int
}

/// Fork: the values and hover breakdown behind the Codex, Claude, and OpenCode API rows. Amounts are the
/// provider's own billing, so they aren't estimated or rounded. Not `SpendTileMapper`'s fold, which has
/// different rules for "Other" and "Unattributed".
enum BilledUsage {
    /// Items shown by name in the breakdown before the rest fold into "Other", like the model lists.
    static let namedCap = 5

    /// Items ranked by cost (then tokens, then name), named by `name`. The empty key is spend reported
    /// without an owner.
    static func items(
        costs: [String: Double], tokens: [String: Int], name: (String) -> String = { $0 }
    ) -> [BilledUsageItem] {
        Set(costs.keys).union(tokens.keys)
            .map { key in
                BilledUsageItem(
                    name: key.isEmpty ? ModelUsageEntry.unattributedModelName : name(key),
                    costUSD: costs[key] ?? 0,
                    tokens: tokens[key] ?? 0
                )
            }
            .filter { $0.costUSD != 0 || $0.tokens != 0 }
            .sorted { lhs, rhs in
                if lhs.costUSD != rhs.costUSD { return lhs.costUSD > rhs.costUSD }
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                return lhs.name < rhs.name
            }
    }

    /// Billed dollars, plus tokens when `includesTokens`, and the breakdown (nil without items).
    static func row(
        _ items: [BilledUsageItem], includesTokens: Bool, sourceNote: String
    ) -> (values: [MetricValue], breakdown: ModelUsageBreakdown?) {
        let totalCost = max(0, items.reduce(0) { $0 + $1.costUSD })
        let totalTokens = items.reduce(0) { $0.addingSaturated($1.tokens) }

        var values = [MetricValue(number: totalCost, kind: .dollars)]
        if includesTokens {
            values.append(MetricValue(number: Double(totalTokens), kind: .count, label: "tokens"))
        }

        var entries = items.prefix(namedCap).map {
            ModelUsageEntry(model: $0.name, totalTokens: $0.tokens, costUSD: $0.costUSD)
        }
        let rest = items.dropFirst(namedCap)
        if !rest.isEmpty {
            entries.append(ModelUsageEntry(
                model: ModelUsageEntry.otherModelName,
                totalTokens: rest.reduce(0) { $0.addingSaturated($1.tokens) },
                costUSD: rest.reduce(0) { $0 + $1.costUSD },
                variants: rest.map { ModelUsageVariant(model: $0.name, totalTokens: $0.tokens, costUSD: $0.costUSD) }
            ))
        }
        let breakdown = entries.isEmpty ? nil : ModelUsageBreakdown(
            totalTokens: totalTokens,
            totalCostUSD: totalCost,
            models: entries,
            sourceNote: sourceNote
        )
        return (values, breakdown)
    }
}
