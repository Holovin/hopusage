import Foundation

/// Fork: turns OpenCode Console answers into the OpenCode card's API Balance row — the last 30 days'
/// spend and the Zen balance left, per model on hover. Amounts come in micro-cents (`499873328` is
/// $4.99873328), often as numeric strings.
enum OpenCodeConsoleMapper {
    static let label = "API Balance"
    static let microCentsPerDollar = 100_000_000.0
    static let billingScope = "billing:read"
    static let usageScope = "usage:read"

    struct Identity: Equatable {
        var workspaceID: String
        /// `nil` when `/v2/me` doesn't list scopes: the endpoints themselves then decide.
        var scopes: Set<String>?
    }

    static func identity(_ data: Data) throws -> Identity {
        guard let object = ProviderParse.jsonObject(data),
              let workspace = object["workspace"] as? [String: Any],
              let id = workspace["id"] as? String, !id.isEmpty
        else { throw OpenCodeConsoleError.invalidResponse }
        let scopes = (object["scopes"] as? [String]).map(Set.init)
        return Identity(workspaceID: id, scopes: scopes)
    }

    /// The Zen balance as dollars: what can still be spent (`availableMicroCents`), else the balance.
    static func balance(_ data: Data) throws -> Double {
        guard let object = ProviderParse.jsonObject(data),
              let microCents = ProviderParse.number(object["availableMicroCents"])
                ?? ProviderParse.number(object["balanceMicroCents"])
        else { throw OpenCodeConsoleError.invalidResponse }
        return max(0, microCents / microCentsPerDollar)
    }

    /// Spend per model across every row of the usage export.
    static func models(csv data: Data) throws -> [ClaudeAPIUsageMapper.ModelUsage] {
        guard let text = String(data: data, encoding: .utf8) else { throw OpenCodeConsoleError.invalidResponse }
        let rows = parseCSV(text)
        guard let header = rows.first else { throw OpenCodeConsoleError.invalidResponse }
        let column = Dictionary(header.enumerated().map { ($1.trimmingCharacters(in: .whitespaces), $0) }) { first, _ in first }
        guard let modelIndex = column["model"],
              let costIndex = column["cost_micro_cents"] ?? column["cost_usd"]
        else { throw OpenCodeConsoleError.invalidResponse }
        let costIsMicroCents = column["cost_micro_cents"] != nil
        let tokenIndexes = ["input_tokens", "output_tokens", "cache_read_tokens",
                            "cache_write_5m_tokens", "cache_write_1h_tokens"].compactMap { column[$0] }

        var costs: [String: Double] = [:]
        var tokens: [String: Int] = [:]
        for row in rows.dropFirst() where row.count == header.count {
            let model = row[modelIndex]
            if let cost = ProviderParse.number(row[costIndex]) {
                costs[model, default: 0] += costIsMicroCents ? cost / microCentsPerDollar : cost
            }
            let count = tokenIndexes.map { ProviderParse.counter(row[$0]) ?? 0 }.reduce(0) { $0.addingSaturated($1) }
            tokens[model] = (tokens[model] ?? 0).addingSaturated(count)
        }
        return ClaudeAPIUsageMapper.models(costs: costs, tokens: tokens)
    }

    /// "$0.04 · $5.00 left": the last 30 days' spend, then the balance left, with the per-model
    /// breakdown on hover. Either half shows alone when only it answered; `nil` when neither did.
    static func line(models: [ClaudeAPIUsageMapper.ModelUsage]?, balance: Double?, now: Date) -> MetricLine? {
        var values: [MetricValue] = []
        var breakdown: ModelUsageBreakdown?
        if let models {
            let usage = ClaudeAPIUsageMapper.usageLine(models: models, includesTokens: false, periodStart: now,
                                                       sourceNote: "From the OpenCode usage export, last 30 days")
            if case .values(_, let spent, _, _, _, let models) = usage {
                values += spent
                breakdown = models
            }
        }
        if let balance {
            values.append(MetricValue(number: balance, kind: .dollars, label: "left"))
        }
        guard !values.isEmpty else { return nil }
        return .values(label: label, values: values, modelBreakdown: breakdown)
    }

    /// RFC 4180 rows: commas inside quotes, doubled quotes, and CRLF line ends. Blank lines are dropped.
    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var iterator = text.makeIterator()
        var pending: Character?
        while let char = pending ?? iterator.next() {
            pending = nil
            if inQuotes {
                if char == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { field.append("\"") } else { inQuotes = false; pending = next }
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(char)
                }
                continue
            }
            switch char {
            case "\"": inQuotes = true
            case ",": row.append(field); field = ""
            case "\n", "\r\n", "\r":
                row.append(field); field = ""
                if row != [""] { rows.append(row) }
                row = []
            default: field.append(char)
            }
        }
        row.append(field)
        if row != [""] { rows.append(row) }
        return rows
    }
}
