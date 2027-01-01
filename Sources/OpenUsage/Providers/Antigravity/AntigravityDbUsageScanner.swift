import Foundation

/// Reads token accounting from Antigravity's local conversation databases, discovered by FelixIsaac
/// in openusage#1058/#1120. Transcript JSONL files contain no usable generation token counts.
///
/// SQLite streams one row at a time and skips oversized protobufs before copying them. Real
/// Antigravity sessions can contain generation blobs hundreds of megabytes in size.
actor AntigravityDbUsageScanner {
    /// Fork: 32 MiB. A conversation's last generation carries its whole context (1–7 MB seen), and
    /// skipping it dropped about 1% of tokens; larger blobs (hundreds of MB) are still skipped.
    static let maximumBlobBytes = 32 * 1_048_576

    private let sqlite: AntigravityDatabaseReading
    private let conversationsDirectories: @Sendable () throws -> [String]
    private let readFailureReporter: UsageLogReadFailureReporter
    private let oversizedBlobReporter: UsageLogReadFailureReporter
    private var scanCache: [String: CachedDatabase] = [:]

    init(
        sqlite: AntigravityDatabaseReading = AntigravityDatabase(),
        conversationsDirectories: @escaping @Sendable () throws -> [String] = AntigravityDbUsageScanner.defaultConversationsDirectories,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil,
        oversizedBlobWarning: UsageLogReadFailureReporter.Warning? = nil
    ) {
        self.sqlite = sqlite
        self.conversationsDirectories = conversationsDirectories
        self.readFailureReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("antigravity"),
            warning: readFailureWarning
        )
        self.oversizedBlobReporter = UsageLogReadFailureReporter(
            logTag: LogTag.plugin("antigravity"),
            warning: oversizedBlobWarning ?? { count in
                let noun = count == 1 ? "database" : "databases"
                AppLog.warn(LogTag.plugin("antigravity"), "Skipped oversized generation records in \(count) Antigravity \(noun)")
            }
        )
    }

    static let defaultConversationsDirectories: @Sendable () throws -> [String] = {
        try conversationsDirectories(underGeminiHome: geminiHome)
    }

    static var geminiHome: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini").path
    }

    /// Each Antigravity surface keeps its own store under `~/.gemini/antigravity*/conversations`: the
    /// `agy` CLI, the IDE, the Antigravity 2.0 app, and ACP-hosted sessions. Discovering them by name
    /// means a new surface is picked up without a release.
    /// A missing `~/.gemini` means Antigravity was never installed and yields no stores; any other
    /// listing failure (a permission problem, an I/O error) is surfaced instead of read as "no usage".
    /// Every candidate store is returned, even one without a `conversations` child: the scan's
    /// listing treats a missing directory as empty and reports one it cannot read, whereas an
    /// existence check here would drop an unreadable store as if it held no usage.
    static func conversationsDirectories(underGeminiHome geminiHome: String) throws -> [String] {
        try listDirectoryNames(at: geminiHome)
            .filter { $0.hasPrefix("antigravity") }
            .sorted()
            .map { geminiHome.trimmingTrailingSlashes + "/" + $0 + "/conversations" }
    }

    func scan(daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing) async -> LogUsageScan? {
        var failingPaths: [String: String] = [:]
        var directories: [String] = []
        do {
            directories = try conversationsDirectories().map(expandHome)
        } catch {
            failingPaths[Self.geminiHome] = error.localizedDescription
        }

        let discovered = Self.discoverDatabaseFiles(in: directories)
        let paths = discovered.paths
        failingPaths.merge(discovered.failures) { current, _ in current }

        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        // The home listing is checked every scan, so a remembered listing failure clears once it recovers.
        let checkedPaths = Set(paths).union(directories).union([Self.geminiHome])
        scanCache = scanCache.filter {
            checkedPaths.contains($0.key) && $0.value.fingerprint.latestModification >= since
        }

        var accumulator = DailyUsageAccumulator()
        var oversizedPaths: Set<String> = []

        for path in paths {
            guard !Task.isCancelled else { return nil }
            do {
                let cached = try cachedDatabase(path: path, since: since)
                guard !Task.isCancelled else { return nil }
                guard let cached else { continue }
                for event in cached.events {
                    Self.accumulate(event, since: since, pricing: pricing, into: &accumulator)
                }
                if cached.sawOversizedBlob {
                    oversizedPaths.insert(path)
                }
            } catch {
                failingPaths[path] = error.localizedDescription
            }
        }

        let newlyFailing = await readFailureReporter.update(
            checkedPaths: checkedPaths,
            failingPaths: Set(failingPaths.keys)
        )
        for path in newlyFailing.sorted() {
            AppLog.warn(LogTag.plugin("antigravity"), "usage query failed for \(path): \(failingPaths[path] ?? "unknown error")")
        }

        let newlyOversized = await oversizedBlobReporter.update(
            checkedPaths: checkedPaths,
            failingPaths: oversizedPaths
        )
        for path in newlyOversized.sorted() {
            AppLog.warn(LogTag.plugin("antigravity"), "generation records larger than \(Self.maximumBlobBytes) bytes skipped in \(path)")
        }

        let result = accumulator.build()
        return result.series.daily.isEmpty && result.unknownModelsByDay.isEmpty ? nil : result
    }

    private func cachedDatabase(path: String, since: Date) throws -> CachedDatabase? {
        let fingerprint = try DatabaseFingerprint(path: path)
        guard fingerprint.latestModification >= since else { return nil }

        if let cached = scanCache[path], cached.fingerprint == fingerprint, cached.windowStart <= since {
            return cached
        }

        var cached = scanCache[path]
        if cached?.fingerprint.databaseIdentifier != fingerprint.databaseIdentifier
            || (cached?.fingerprint.databaseSize ?? 0) > fingerprint.databaseSize
            || (cached?.windowStart ?? since) > since
        {
            cached = nil
        }

        var refreshed = cached ?? CachedDatabase(fingerprint: fingerprint, windowStart: since)
        refreshed.fingerprint = fingerprint
        refreshed.windowStart = since
        refreshed.events.removeAll {
            Date(timeIntervalSince1970: TimeInterval($0.timestampSeconds)) < since
        }
        let added = try sqlite.read(
            path: path, after: refreshed.lastIndex, hadSteps: refreshed.hasStepMetadata,
            pending: refreshed.pending, since: since
        )
        guard !Task.isCancelled else { return nil }
        if added.hasSteps, refreshed.hasStepMetadata == false {
            refreshed.events.removeAll()
            refreshed.sawOversizedBlob = false
        }
        refreshed.hasStepMetadata = added.hasSteps
        refreshed.lastIndex = added.lastIndex
        refreshed.pending = added.pending
        refreshed.sawOversizedBlob = refreshed.sawOversizedBlob || added.sawOversizedBlob
        refreshed.events.append(contentsOf: added.events)
        scanCache[path] = refreshed
        return refreshed
    }

    private static func accumulate(
        _ event: AntigravityProtoDecoder.GenerationEvent,
        since: Date,
        pricing: ModelPricing,
        into accumulator: inout DailyUsageAccumulator
    ) {
        let date = Date(timeIntervalSince1970: TimeInterval(event.timestampSeconds))
        guard date >= since else { return }

        let inputAndCached = event.inputTokens.addingReportingOverflow(event.cacheReadTokens)
        let total = inputAndCached.partialValue.addingReportingOverflow(event.outputTokens)
        guard !inputAndCached.overflow, !total.overflow, total.partialValue > 0 else { return }

        let day = accumulator.dayKey(from: date)
        let tokens = TokenBreakdown(
            input: event.inputTokens,
            cacheRead: event.cacheReadTokens,
            output: event.outputTokens
        )

        let candidates = Self.modelCandidates(id: event.modelID, label: event.label)
        for model in candidates {
            if let cost = pricing.estimatedCostDollars(model: model, tokens: tokens) {
                accumulator.add(
                    day: day, tokens: total.partialValue, cost: cost,
                    // Catalog keys carry a `-preview` suffix that means nothing to a reader.
                    model: pricing.familyName(for: model, stripping: ["-preview"])
                )
                return
            }
        }
        accumulator.addUnknownModel(
            day: day, model: candidates.first ?? Self.unknownModel
        )
    }

    /// Shown in the unknown-model warning for a generation whose blob names no model at all.
    static let unknownModel = "Unknown Antigravity Model"

    /// Names to price by, in order of preference. Antigravity logs `gemini-default` /
    /// `gemini-pro-default` as the ID when the picker is on its default choice and records the model
    /// that served the turn as the label, so placeholders prefer the label and fall back to the ID.
    /// Subagent tiers (`flash_lite`, `flash`, `pro`) resolve through a server-sent `TieredModelConfig`
    /// and log the result with a `-tiered` suffix; that is the same model at the same rate, so it is
    /// shown under the base name.
    static func modelCandidates(id: String?, label: String?) -> [String] {
        let id = id.map { $0.hasSuffix("-tiered") ? String($0.dropLast("-tiered".count)) : $0 }
        let isPlaceholder = id?.hasSuffix("-default") ?? false
        return (isPlaceholder ? [label, id] : [id, label]).compactMap { $0 }
    }

    /// The `.db` files under every conversations directory, with each directory's listing failure
    /// recorded rather than read as "no usage". Symlinked or repeated stores
    /// (`~/.gemini/antigravity-2 -> antigravity`) resolve to the same files; scanning both would
    /// count the same conversations twice, so resolved paths are kept only once.
    private static func discoverDatabaseFiles(
        in directories: [String]
    ) -> (paths: [String], failures: [String: String]) {
        var paths: [String] = []
        var failures: [String: String] = [:]
        var seen: Set<String> = []

        for directory in directories {
            do {
                for path in try databaseFiles(in: directory)
                where seen.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path).inserted {
                    paths.append(path)
                }
            } catch {
                failures[directory] = error.localizedDescription
            }
        }
        return (paths, failures)
    }

    private static func databaseFiles(in directory: String) throws -> [String] {
        try listDirectoryNames(at: directory)
            .filter { $0.hasSuffix(".db") }
            .sorted()
            .map { directory.trimmingTrailingSlashes + "/" + $0 }
    }

    /// A directory that does not exist holds nothing; any other listing failure (a permission
    /// problem, an I/O error) is surfaced to the caller instead of read as "no usage".
    private static func listDirectoryNames(at path: String) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private struct DatabaseFingerprint: Equatable {
        let databaseIdentifier: UInt64
        let databaseSize: Int64
        let databaseModification: Date
        let walSize: Int64?
        let walModification: Date?

        init(path: String) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            databaseIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            databaseSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            databaseModification = attributes[.modificationDate] as? Date ?? .distantPast

            do {
                let walAttributes = try FileManager.default.attributesOfItem(atPath: path + "-wal")
                walSize = (walAttributes[.size] as? NSNumber)?.int64Value ?? 0
                walModification = walAttributes[.modificationDate] as? Date ?? .distantPast
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                walSize = nil
                walModification = nil
            }
        }

        var latestModification: Date {
            max(databaseModification, walModification ?? .distantPast)
        }
    }

    private struct CachedDatabase {
        var fingerprint: DatabaseFingerprint
        var windowStart: Date
        var lastIndex = -1
        var pending: [Int: Int] = [:]
        var events: [AntigravityProtoDecoder.GenerationEvent] = []
        var sawOversizedBlob = false
        /// Whether `steps.metadata` exists; nil until the first probe, and re-probed while false.
        var hasStepMetadata: Bool?
    }
}
