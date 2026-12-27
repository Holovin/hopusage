import Foundation

/// Fork: turns the OpenAI organization Costs / Usage / Projects payloads into the Codex card's API Usage
/// row and its per-project hover breakdown.
enum OpenAIAPIUsageMapper {
    static let label = "API Usage"

    struct BucketPage {
        var buckets: [[String: Any]]
        var nextPage: String?
        /// OpenAI says more pages follow. With no `nextPage` that is a page we cannot reach.
        var hasMore = false
    }

    struct ProjectsPage {
        var names: [String: String]
        var hasMore: Bool
        var lastID: String?
    }

    static func bucketPage(_ body: Data) -> BucketPage? {
        guard let object = ProviderParse.jsonObject(body), let data = object["data"] as? [[String: Any]] else {
            return nil
        }
        let hasMore = (object["has_more"] as? Bool) == true
        let next = hasMore ? object["next_page"] as? String : nil
        return BucketPage(buckets: data, nextPage: next?.isEmpty == false ? next : nil, hasMore: hasMore)
    }

    static func projectsPage(_ body: Data) -> ProjectsPage? {
        guard let object = ProviderParse.jsonObject(body), let data = object["data"] as? [[String: Any]] else {
            return nil
        }
        var names: [String: String] = [:]
        for project in data {
            guard let id = project["id"] as? String else { continue }
            let name = (project["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            names[id] = name?.isEmpty == false ? name : id
        }
        return ProjectsPage(names: names, hasMore: (object["has_more"] as? Bool) == true,
                            lastID: object["last_id"] as? String)
    }

    /// Dollars per project id across every cost bucket.
    static func costsByProject(_ buckets: [[String: Any]]) -> [String: Double] {
        var totals: [String: Double] = [:]
        for result in results(buckets) {
            let amount = result["amount"] as? [String: Any]
            guard let value = ProviderParse.number(amount?["value"]) else { continue }
            totals[projectID(result), default: 0] += value
        }
        return totals
    }

    /// Input + output tokens per project id across every completions usage bucket.
    static func tokensByProject(_ buckets: [[String: Any]]) -> [String: Int] {
        var totals: [String: Int] = [:]
        for result in results(buckets) {
            guard let input = ProviderParse.counter(result["input_tokens"]),
                  let output = ProviderParse.counter(result["output_tokens"]) else {
                AppLog.warn(LogTag.plugin("openai-api"), "skipped a usage result with an invalid token counter")
                continue
            }
            let id = projectID(result)
            totals[id] = (totals[id] ?? 0).addingSaturated(input.addingSaturated(output))
        }
        return totals
    }

    /// Projects ranked by cost, with names resolved from `names` (falling back to the id).
    static func projects(costs: [String: Double], tokens: [String: Int], names: [String: String]) -> [BilledUsageItem] {
        BilledUsage.items(costs: costs, tokens: tokens) { names[$0] ?? $0 }
    }

    /// The API Usage row: billed dollars, plus tokens when the usage endpoint answered, with the
    /// per-project breakdown on hover.
    static func usageLine(projects: [BilledUsageItem], includesTokens: Bool, periodStart: Date) -> MetricLine {
        let row = BilledUsage.row(projects, includesTokens: includesTokens,
                                  sourceNote: "From the OpenAI Costs API since \(periodLabel(periodStart))")
        return .values(label: label, values: row.values, modelBreakdown: row.breakdown)
    }

    private static func results(_ buckets: [[String: Any]]) -> [[String: Any]] {
        buckets.flatMap { ($0["results"] as? [[String: Any]]) ?? [] }
    }

    private static func projectID(_ result: [String: Any]) -> String {
        (result["project_id"] as? String) ?? ""
    }

    static func periodLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.setLocalizedDateFormatFromTemplate("MMM d")
        return formatter.string(from: date)
    }
}

/// Fork: where the current OpenAI API usage period began — midnight on the chosen day of this month, or
/// of last month while that day is still ahead. A month without the day starts on its last day.
enum OpenAIAPIPeriod {
    static func start(day: Int, now: Date, calendar: Calendar = .current) -> Date {
        let day = min(max(day, 1), 31)
        let thisMonth = calendar.dateComponents([.year, .month], from: now)
        if let start = anchor(day: day, month: thisMonth, calendar: calendar), start <= now {
            return start
        }
        guard let firstOfMonth = calendar.date(from: thisMonth),
              let previous = calendar.date(byAdding: .month, value: -1, to: firstOfMonth),
              let start = anchor(day: day, month: calendar.dateComponents([.year, .month], from: previous), calendar: calendar)
        else { return calendar.startOfDay(for: now) }
        return start
    }

    private static func anchor(day: Int, month: DateComponents, calendar: Calendar) -> Date? {
        guard let firstOfMonth = calendar.date(from: month),
              let days = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return nil }
        var components = month
        components.day = min(day, days.count)
        return calendar.date(from: components).map(calendar.startOfDay(for:))
    }
}
