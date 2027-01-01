import Foundation

/// Reads Codex-subscription usage produced inside OpenCode and returns it in the same normalized shape
/// as Codex's native and pi scanners. OpenCode records both ChatGPT OAuth and ordinary OpenAI API-key
/// traffic as `providerID = openai`, so a database's rows are eligible only while that database's
/// current OpenCode credential is explicitly OAuth. This avoids charging API-key traffic to the
/// Codex subscription card.
///
/// Reads both the v1 `message` and v2 `session_message` tables: OpenCode 2 moved assistant messages
/// to the new table, so a v1-only query returns zero rows there.
struct OpenCodeCodexUsageScanner: Sendable {
    private let authStore: OpenCodeAuthStore
    private let sqlite: SQLiteRowReading
    private let databasePaths: @Sendable () throws -> [String]
    private let readFailureReporter: UsageLogReadFailureReporter

    init(
        authStore: OpenCodeAuthStore = OpenCodeAuthStore(),
        sqlite: SQLiteRowReading = SystemSQLite(),
        databasePaths: @escaping @Sendable () throws -> [String] = OpenCodeUsageScanner.defaultDatabasePaths,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil
    ) {
        self.authStore = authStore
        self.sqlite = sqlite
        self.databasePaths = databasePaths
        self.readFailureReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("opencode"),
            warning: readFailureWarning
        )
    }

    /// Best-effort supplementary scan: failures are logged loudly but never hide Codex's live quota
    /// meters or native history. This matches pi's role as an optional local source.
    func scan(now: Date, daysBack: Int = 30, pricing: ModelPricing, fallbackModel: String? = nil) async -> LogUsageScan? {
        let paths: [String]
        do {
            paths = try databasePaths()
        } catch {
            AppLog.warn(LogTag.plugin("opencode"), "Codex usage database discovery failed: \(error.localizedDescription)")
            return nil
        }
        guard !paths.isEmpty else { return nil }

        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let cutoffMs = Int(since.timeIntervalSince1970 * 1000)
        var usage = Usage(since: since, rates: .init(pricing: pricing, fallbackModel: fallbackModel))
        var failures: [String: String] = [:]
        var readAny = false
        var anyOAuth = false
        for path in paths {
            do {
                // Each channel database is judged by its own credential: a stable API key must not
                // hide preview OAuth usage, and one channel's login time must not bound another's rows.
                let credential = try authStore.openAICredential(databasePath: path)
                guard credential.isOAuth else { continue }
                anyOAuth = true
                // A database with no message tables has nothing to contribute; skip it rather than let
                // the query fail and drop every other database's rows.
                guard let tables = try Self.messageTables(in: path, sqlite: sqlite) else { continue }
                let oauthSinceMs = credential.since.map { Int($0.timeIntervalSince1970 * 1000) }
                let sql = Self.dataSQL(cutoffMs: cutoffMs, tables: tables, oauthSinceMs: oauthSinceMs)
                usage = try sqlite.reduceRows(path: path, sql: sql, into: usage) { state, row in
                    state.record(row)
                } ?? usage
                readAny = true
            } catch is CancellationError {
                return nil
            } catch {
                failures[path] = error.localizedDescription
            }
        }
        // Edge-triggered like the OpenCode card's own scanner: a persistently locked database warns
        // once per new failure, not on every refresh.
        let newlyFailing = await readFailureReporter.update(
            checkedPaths: Set(paths), failingPaths: Set(failures.keys)
        )
        for path in newlyFailing.sorted() {
            AppLog.warn(
                LogTag.plugin("opencode"),
                "Codex usage query failed for \(path): \(failures[path] ?? "unknown error")"
            )
        }
        // No OAuth channel means nothing to attribute. Databases without message tables never vote:
        // every readable one either succeeded or failed.
        guard anyOAuth, readAny || failures.isEmpty else { return nil }

        return usage.finish()
    }

    private struct Usage {
        let since: Date
        var rates: CodexUsagePricing.ScanRates
        var accumulator = DailyUsageAccumulator()
        var byID: [String: Row] = [:]

        /// Copied channel databases and migrations can repeat a message. Keep only the newest
        /// copy (then the larger token total). Rows without IDs are independent.
        mutating func record(_ values: SQLiteRow) {
            guard let row = Row(values), row.timestamp >= since else { return }
            guard let id = values.string(9)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
                price(row)
                return
            }
            if let existing = byID[id],
               existing.timestamp > row.timestamp ||
               (existing.timestamp == row.timestamp && existing.reportedTotalTokens >= row.reportedTotalTokens) {
                return
            }
            byID[id] = row
        }

        mutating func finish() -> LogUsageScan {
            for row in byID.values { price(row) }
            return accumulator.build()
        }

        private mutating func price(_ row: Row) {
            guard let model = row.model.nilIfEmpty else { return }
            let day = accumulator.dayKey(from: row.timestamp)
            let quote = rates.quote(for: model, at: row.timestamp)
            if quote.unknown, row.reportedTotalTokens > 0 { accumulator.addUnknownModel(day: day, model: model) }
            guard let cost = quote.cost(row.tokens, at: row.timestamp) else { return }
            accumulator.add(
                day: day, tokens: row.reportedTotalTokens, cost: cost, model: model,
                fallbackPricingModel: quote.fallbackModel
            )
        }
    }

    private struct Row {
        let timestamp: Date
        let model: String
        let tokens: TokenBreakdown
        let reportedTotalTokens: Int

        init?(_ values: SQLiteRow) {
            // The Codex OAuth plugin records zero cost. Positive costs belong to API-key traffic.
            guard values.columnCount >= 10, let milliseconds = values.number(0), values.number(1) == 0
            else { return nil }
            func count(_ index: Int32) -> Int { Int(min(max(values.number(index) ?? 0, 0), 1e15)) }
            timestamp = Date(timeIntervalSince1970: milliseconds / 1000)
            model = (values.string(3) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            tokens = TokenBreakdown(
                input: count(4), cacheWrite5m: count(6), cacheRead: count(5), output: count(7) + count(8)
            )
            // OpenCode's own total is only a fallback. The buckets are what gets priced.
            reportedTotalTokens = tokens.totalTokens > 0 ? tokens.totalTokens : count(2)
        }
    }

    /// Which assistant-message tables a database holds. OpenCode 2 creates both and never drops the
    /// legacy one, so most installs have `.all`, but an early 1.18.x build can hold only
    /// `session_message`. Naming a missing table fails statement preparation, which would read as an
    /// unreadable database, so the scanner asks before it queries.
    struct MessageTables: OptionSet, Sendable {
        let rawValue: Int

        /// The legacy `message` table (OpenCode 1).
        static let v1 = MessageTables(rawValue: 1)
        /// The `session_message` table (OpenCode 2).
        static let v2 = MessageTables(rawValue: 2)
        static let all: MessageTables = [.v1, .v2]
    }

    static let messageTablesSQL =
        "SELECT group_concat(name) FROM sqlite_master WHERE type='table' AND name IN ('message','session_message');"

    /// The message tables a database holds, or `nil` when it holds neither (the caller skips it).
    static func messageTables(in path: String, sqlite: SQLiteRowReading) throws -> MessageTables? {
        let names = try sqlite.queryValue(path: path, sql: messageTablesSQL)?
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        var tables: MessageTables = []
        if names.contains("message") { tables.insert(.v1) }
        if names.contains("session_message") { tables.insert(.v2) }
        return tables.isEmpty ? nil : tables
    }

    /// Ten usage columns in `Row` order, projected over the unioned table bodies so the two
    /// schemas can't drift apart.
    private static let dataProjection = """
        SELECT COALESCE(json_extract(data,'$.time.completed'),time_created),
                 json_extract(data,'$.cost'),
                 COALESCE(json_extract(data,'$.tokens.total'),0),
                 COALESCE(json_extract(data,'$.model.id'), json_extract(data,'$.modelID')),
                 COALESCE(json_extract(data,'$.tokens.input'),0),
                 COALESCE(json_extract(data,'$.tokens.cache.read'),0),
                 COALESCE(json_extract(data,'$.tokens.cache.write'),0),
                 COALESCE(json_extract(data,'$.tokens.output'),0),
                 COALESCE(json_extract(data,'$.tokens.reasoning'),0),
                 id
        FROM
        """

    private static let completedAssistant =
        "(json_type(data,'$.time.completed') IN ('integer','real') OR json_type(data,'$.finish') = 'text')"

    /// One table's eligible rows. OpenCode recorded OAuth Codex traffic as `$.providerID = 'openai'`
    /// on the v1 table and `$.model.providerID` on the v2 one; `role` is the per-schema completion
    /// predicate. The zero-cost filter is shared: the built-in Codex OAuth plugin writes every model
    /// rate as zero, so a positive cost is API-key traffic that must stay off the Codex card.
    private static func rowsSQL(table: String, role: String, creationCutoffMs: Int, extra: String = "") -> String {
        """
          SELECT time_created, id, data FROM \(table)
          WHERE time_created >= \(creationCutoffMs)
            AND json_valid(data)
            AND COALESCE(json_extract(data,'$.model.providerID'), json_extract(data,'$.providerID')) = 'openai'
            AND json_type(data,'$.cost') IN ('integer','real')
            AND json_extract(data,'$.cost') = 0
            AND \(role)\(extra)
        """
    }

    /// `oauthSinceMs` bounds only the v2 branch: zero cost alone doesn't prove subscription usage
    /// there, because experimental 1.18.x builds recorded zero cost for paid API-key traffic too, so
    /// v2 rows count only from the OAuth credential's creation on. v1 rows priced paid traffic
    /// correctly and need no bound — and since the bound sits inside the v2 branch, a migrated v1 copy
    /// of an older row still survives the union and dedup.
    static func dataSQL(cutoffMs: Int, tables: MessageTables = .all, oauthSinceMs: Int? = nil) -> String {
        let creationCutoffMs = cutoffMs - 7 * 86_400_000
        var bodies: [String] = []
        if tables.contains(.v1) {
            bodies.append(rowsSQL(
                table: "message",
                role: "json_extract(data,'$.role') = 'assistant' AND \(completedAssistant)",
                creationCutoffMs: creationCutoffMs
            ))
        }
        if tables.contains(.v2) {
            // Compaction summaries complete via `$.status`, not the assistant markers.
            bodies.append(rowsSQL(
                table: "session_message",
                role: "((type = 'assistant' AND \(completedAssistant)) OR (type = 'compaction' AND json_extract(data,'$.status') = 'completed'))",
                creationCutoffMs: creationCutoffMs,
                extra: oauthSinceMs.map {
                    "\n            AND COALESCE(json_extract(data,'$.time.completed'),time_created) >= \($0)"
                } ?? ""
            ))
        }
        let source = "(\n" + bodies.joined(separator: "\n          UNION ALL\n") + "\n        )"
        return "\(dataProjection)\n\(source)\nWHERE COALESCE(json_extract(data,'$.time.completed'),time_created) >= \(cutoffMs);"
    }
}
