import Foundation

/// Fork: turns OpenCode Console answers into the OpenCode card's Zen Balance and API Usage rows.
/// Amounts come in micro-cents (`499873328` is $4.99873328), often as numeric strings.
enum OpenCodeConsoleMapper {
    static let balanceLabel = "Zen Balance"
    static let usageLabel = ClaudeAPIUsageMapper.label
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
    static func balanceLine(_ data: Data) throws -> MetricLine {
        guard let object = ProviderParse.jsonObject(data),
              let microCents = ProviderParse.number(object["availableMicroCents"])
                ?? ProviderParse.number(object["balanceMicroCents"])
        else { throw OpenCodeConsoleError.invalidResponse }
        return .values(
            label: balanceLabel,
            values: [MetricValue(number: max(0, microCents / microCentsPerDollar), kind: .dollars)]
        )
    }

    /// Spend per model from the usage export's rows on or after `periodStart`'s day. The export's `day`
    /// column is a `yyyy-MM-dd` date.
    static func models(csv data: Data, periodStart: Date, calendar: Calendar = .current) throws -> [ClaudeAPIUsageMapper.ModelUsage] {
        guard let text = String(data: data, encoding: .utf8) else { throw OpenCodeConsoleError.invalidResponse }
        let rows = parseCSV(text)
        guard let header = rows.first else { throw OpenCodeConsoleError.invalidResponse }
        let column = Dictionary(header.enumerated().map { ($1.trimmingCharacters(in: .whitespaces), $0) }) { first, _ in first }
        guard let dayIndex = column["day"], let modelIndex = column["model"],
              let costIndex = column["cost_micro_cents"] ?? column["cost_usd"]
        else { throw OpenCodeConsoleError.invalidResponse }
        let costIsMicroCents = column["cost_micro_cents"] != nil
        let tokenIndexes = ["input_tokens", "output_tokens", "cache_read_tokens",
                            "cache_write_5m_tokens", "cache_write_1h_tokens"].compactMap { column[$0] }
        let firstDay = dayString(periodStart, calendar: calendar)

        var costs: [String: Double] = [:]
        var tokens: [String: Int] = [:]
        for row in rows.dropFirst() where row.count == header.count {
            guard row[dayIndex] >= firstDay else { continue }
            let model = row[modelIndex]
            if let cost = ProviderParse.number(row[costIndex]) {
                costs[model, default: 0] += costIsMicroCents ? cost / microCentsPerDollar : cost
            }
            let count = tokenIndexes.map { ProviderParse.counter(row[$0]) ?? 0 }.reduce(0) { $0.addingSaturated($1) }
            tokens[model] = (tokens[model] ?? 0).addingSaturated(count)
        }
        return ClaudeAPIUsageMapper.models(costs: costs, tokens: tokens)
    }

    static func usageLine(models: [ClaudeAPIUsageMapper.ModelUsage], periodStart: Date) -> MetricLine {
        ClaudeAPIUsageMapper.usageLine(models: models, includesTokens: true, periodStart: periodStart,
                                       source: "the OpenCode usage export")
    }

    static func dayString(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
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
