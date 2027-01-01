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
    @concurrent
    static func parseExport(_ data: Data) async throws -> [BilledUsageItem] {
        try models(csv: data)
    }

    private struct Columns {
        let count: Int
        let model: Int
        let cost: Int
        let costIsMicroCents: Bool
        let tokens: [Int]

        init(header: [String]) throws {
            let columns = Dictionary(header.enumerated().map { ($1.trimmingCharacters(in: .whitespaces), $0) }) { first, _ in first }
            guard let model = columns["model"], let cost = columns["cost_micro_cents"] ?? columns["cost_usd"]
            else { throw OpenCodeConsoleError.invalidResponse }
            self.model = model
            self.cost = cost
            count = header.count
            costIsMicroCents = columns["cost_micro_cents"] != nil
            tokens = ["input_tokens", "output_tokens", "cache_read_tokens",
                      "cache_write_5m_tokens", "cache_write_1h_tokens"].compactMap { columns[$0] }
        }
    }

    static func models(csv data: Data) throws -> [BilledUsageItem] {
        var header: Columns?
        var costs: [String: Double] = [:]
        var tokens: [String: Int] = [:]
        try forEachRow(in: data) { row in
            guard let columns = header else {
                header = try Columns(header: row)
                return
            }
            guard row.count == columns.count else { return }
            let model = row[columns.model]
            if let cost = ProviderParse.number(row[columns.cost]) {
                costs[model, default: 0] += columns.costIsMicroCents ? cost / microCentsPerDollar : cost
            }
            let count = columns.tokens.reduce(0) { $0.addingSaturated(ProviderParse.counter(row[$1]) ?? 0) }
            tokens[model] = (tokens[model] ?? 0).addingSaturated(count)
        }
        guard header != nil else { throw OpenCodeConsoleError.invalidResponse }
        return BilledUsage.items(costs: costs, tokens: tokens)
    }

    /// "$0.04 · $5.00 left": the last 30 days' spend, then the balance left, with the per-model
    /// breakdown on hover. Either half shows alone when only it answered; `nil` when neither did.
    static func line(models: [BilledUsageItem]?, balance: Double?) -> MetricLine? {
        var values: [MetricValue] = []
        var breakdown: ModelUsageBreakdown?
        if let models {
            let row = BilledUsage.row(models, includesTokens: false,
                                      sourceNote: "From the OpenCode usage export, last 30 days")
            values += row.values
            breakdown = row.breakdown
        }
        if let balance {
            values.append(MetricValue(number: balance, kind: .dollars, label: "left"))
        }
        guard !values.isEmpty else { return nil }
        return .values(label: label, values: values, modelBreakdown: breakdown)
    }

    /// CSV delimiters are ASCII. Validate UTF-8 once per field and release a row as soon as it is consumed.
    static func forEachRow(in data: Data, _ consume: ([String]) throws -> Void) throws {
        var row: [String] = []
        var field: [UInt8] = []
        var inQuotes = false
        var afterQuote = false

        func finishField() throws {
            guard let value = String(validating: field, as: UTF8.self) else { throw OpenCodeConsoleError.invalidResponse }
            row.append(value)
            field.removeAll(keepingCapacity: true)
        }
        func finishRow() throws {
            try finishField()
            if row.count != 1 || !row[0].isEmpty { try consume(row) }
            row.removeAll(keepingCapacity: true)
        }

        for (index, byte) in data.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if afterQuote {
                afterQuote = false
                if byte == 34 {
                    field.append(byte)
                    continue
                }
                inQuotes = false
            }
            if inQuotes {
                if byte == 34 { afterQuote = true } else { field.append(byte) }
                continue
            }
            switch byte {
            case 34: inQuotes = true
            case 44: try finishField()
            case 10, 13: try finishRow() // CRLF yields one extra empty row, ignored above.
            default: field.append(byte)
            }
        }
        // A final closing quote needs no trailing newline. An open one can have swallowed
        // multiple rows, so no subtotal in this export can be treated as authoritative.
        guard !inQuotes || afterQuote else { throw OpenCodeConsoleError.invalidResponse }
        try finishRow()
    }
}
