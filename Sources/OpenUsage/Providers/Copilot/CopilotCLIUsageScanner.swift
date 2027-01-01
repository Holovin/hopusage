import Foundation

/// Reads the GitHub Copilot desktop app / `copilot` CLI usage log for the spend tiles and trend.
/// Both write one `assistant_usage_events` row per model request to `~/.copilot/session-store.db`,
/// carrying the model, the token counts, and `total_nano_aiu` — the AI credits GitHub charged for it.
/// Dollars come straight from those credits (one AI credit is $0.01), so nothing is re-priced.
/// Sessions the database never indexed are filled in from their `events.jsonl` logs
/// (`CopilotCLIEventLogScanner`), skipping requests the database already holds. Read-only, no network.
/// The daily window behind Today / Yesterday / Last 30 Days and the trend, plus the current billing
/// period's usage (`This Period`) when a period start is known.
struct CopilotCLIUsageScan: Sendable {
    var window: LogUsageScan
    var period: LogUsageScan?
}

struct CopilotCLIUsageScanner: Sendable {
    static let databasePath = "~/.copilot/session-store.db"
    static let nanoPerCredit = 1_000_000_000.0
    /// GitHub bills AI credits at one cent each.
    static let dollarsPerCredit = 0.01

    var sqlite: SQLiteRowReading
    var databasePath: String
    var eventLog: CopilotCLIEventLogScanner

    init(
        sqlite: SQLiteRowReading = SystemSQLite(),
        databasePath: String = CopilotCLIUsageScanner.databasePath,
        eventLog: CopilotCLIEventLogScanner = CopilotCLIEventLogScanner()
    ) {
        self.sqlite = sqlite
        self.databasePath = databasePath
        self.eventLog = eventLog
    }

    /// Per-day tokens, dollars, and per-model breakdown for today plus the previous `daysBack` calendar
    /// days, and the same since `periodStart` (the billing period's first instant) when given. `nil`
    /// when neither the database nor any session log has usage (no CLI / app usage yet) or the scan was
    /// cancelled; throws when the database exists but can't be read.
    func scan(
        now: Date, periodStart: Date? = nil, daysBack: Int = UsageHistoryWindow.previousDays
    ) async throws -> CopilotCLIUsageScan? {
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let earliest = min(since, periodStart ?? since)
        // `created_at` is ISO-8601 UTC; a day of slack keeps every row of the oldest local day, and
        // the exact bounds are applied below after parsing.
        let cutoff = OpenUsageISO8601.string(from: earliest.addingTimeInterval(-86_400))
        let path = (databasePath as NSString).expandingTildeInPath
        let initial = Usage(since: since, periodStart: periodStart)
        let database = try sqlite.reduceRows(path: path, sql: Self.dataSQL(cutoff: cutoff), into: initial) {
            $0.record($1)
        }
        guard let events = await eventLog.read(since: earliest) else { return nil }
        guard database != nil || !events.entries.isEmpty || events.hasReadFailures else { return nil }
        var usage = database ?? initial
        for event in events.entries { usage.record(event) }
        var window = usage.window.build()
        window.hasReadFailures = events.hasReadFailures
        return CopilotCLIUsageScan(
            window: window,
            period: periodStart == nil ? nil : usage.period.build()
        )
    }

    /// The billing period's first instant: one calendar month (UTC) before the Credits reset, which is
    /// when GitHub's monthly allotment restarts. Without a reset date, the start of the current UTC month.
    static func periodStart(resetsAt: Date?, now: Date) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        if let resetsAt, let start = utc.date(byAdding: .month, value: -1, to: resetsAt), start <= now {
            return start
        }
        return utc.date(from: utc.dateComponents([.year, .month], from: now)) ?? now
    }

    /// A request as both sources record it. Input includes cache reads and writes, output includes reasoning.
    private struct RequestKey: Hashable {
        let sessionID: String
        let model: String
        let inputTokens: Int
        let outputTokens: Int
    }

    private struct Usage {
        let since: Date
        let periodStart: Date?
        var window = DailyUsageAccumulator()
        var period = DailyUsageAccumulator()
        var unmatched: [RequestKey: Int] = [:]
        lazy var sqliteDate = sqliteDateFormatter()

        mutating func record(_ row: SQLiteRow) {
            guard let raw = row.string(0),
                  let date = OpenUsageISO8601.date(from: raw) ?? sqliteDate.date(from: raw)
            else { return }
            // Clamp before converting to Int, including when a damaged database stores a huge number.
            func count(_ index: Int32) -> Int { Int(min(max(row.number(index) ?? 0, 0), 1e15)) }
            let key = RequestKey(
                sessionID: row.string(5) ?? "", model: row.string(4) ?? "",
                inputTokens: count(1), outputTokens: count(2)
            )
            unmatched[key, default: 0] += 1
            add(key, at: date, nanoCredits: max(row.number(3) ?? 0, 0))
        }

        /// Consume one database match per event. Identical requests can repeat within a session.
        mutating func record(_ event: CopilotCLIEventLogScanner.Entry) {
            let key = RequestKey(
                sessionID: event.sessionID, model: event.model,
                inputTokens: event.inputTokens, outputTokens: event.outputTokens
            )
            if let count = unmatched[key], count > 0 {
                unmatched[key] = count - 1
                return
            }
            add(key, at: event.timestamp, nanoCredits: event.nanoCredits)
        }

        private mutating func add(_ key: RequestKey, at date: Date, nanoCredits: Double) {
            let tokens = key.inputTokens + key.outputTokens
            let cost = nanoCredits / nanoPerCredit * dollarsPerCredit
            let day = window.dayKey(from: date)
            if date >= since {
                window.add(day: day, tokens: tokens, cost: cost, model: key.model)
            }
            if let periodStart, date >= periodStart {
                period.add(day: day, tokens: tokens, cost: cost, model: key.model)
            }
        }
    }

    static func dataSQL(cutoff: String) -> String {
        """
        SELECT created_at, COALESCE(input_tokens,0), COALESCE(output_tokens,0),
               COALESCE(total_nano_aiu,0), model, session_id
        FROM assistant_usage_events
        WHERE created_at >= '\(cutoff.replacingOccurrences(of: "'", with: ""))';
        """
    }

    /// `created_at` is ISO-8601 (`2026-11-16T13:02:26.520Z`); SQLite's own default is
    /// `2026-11-16 13:02:26` (UTC), accepted too.
    private static func sqliteDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }
}
