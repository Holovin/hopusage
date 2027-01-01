import Foundation
import XCTest
@testable import OpenUsage

/// Count work on every run. Timings are diagnostic only, never pass/fail criteria on a busy CI runner.
/// HOPUSAGE_BENCHMARKS=1 includes a real directory walk and repeated time and memory sampling.
@MainActor
final class PerformanceRegressionTests: XCTestCase {
    func testDashboardResolutionWorkScalesWithVisibleRows() {
        for count in [12, 30] {
            let suite = "PerformanceRegressionTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let providers = (0..<count).map {
                Provider(id: "account\($0)", displayName: "Card \($0)", icon: .providerMark("codex"))
            }
            var descriptors: [WidgetDescriptor] = []
            var onDemand: [String] = []
            for (index, provider) in providers.enumerated() {
                let metrics = count == 12 && index < 2 ? 7 : 6
                for metric in 0..<metrics {
                    let id = "\(provider.id).m\(metric)"
                    // Only half of these cards need a value check to decide whether to show the
                    // caret. The others have an unconditional row after their conditional rows.
                    if metric != 1 {
                        descriptors.append(.values(
                            id: id, provider: provider, title: "m\(metric)",
                            hidesRowAtZero: index.isMultiple(of: 2) || metric < 4
                        ))
                    } else {
                        descriptors.append(.percent(id: id, provider: provider, title: "m\(metric)"))
                    }
                    if metric >= 2 { onDemand.append(id) }
                }
            }
            let registry = WidgetRegistry(providers: providers, descriptors: descriptors)
            let layout = LayoutStore(
                registry: registry, defaults: defaults, defaultMetricIDs: descriptors.map(\.id),
                migrationBaselineMetricIDs: [], defaultPinnedMetricIDs: [], defaultExpandedMetricIDs: onDemand
            )
            let store = WidgetDataStore(
                registry: registry, providers: [], cache: ProviderSnapshotCache(userDefaults: defaults),
                defaults: defaults
            )
            let lines: [MetricLine] = (0..<7).map {
                if $0 != 1 {
                    return .values(label: "m\($0)", values: [MetricValue(number: 1, kind: .count)])
                }
                return .progress(label: "m\($0)", used: 40, limit: 100, format: .percent, resetsAt: nil, periodDurationMs: nil)
            }
            for provider in providers {
                store.snapshots[provider.id] = ProviderSnapshot(
                    providerID: provider.id, displayName: provider.displayName, lines: lines, refreshedAt: Date()
                )
            }

            for expanded in [false, true] {
                let start = ContinuousClock.now
                let groups = layout.displayGroups
                let grouped = ContinuousClock.now
                var resolutions = 0
                var probes = 0
                var populated = 0
                for group in groups {
                    let rows = group.resolved(
                        expanded: expanded, descriptor: layout.descriptor(for:),
                        data: { descriptor in
                            resolutions += 1
                            return store.data(for: descriptor)
                        },
                        primaryData: { descriptor in
                            probes += 1
                            return store.primaryData(for: descriptor)
                        }
                    )
                    populated += rows.visibleData.filter(\.hasData).count
                }
                print("Dashboard \(count) cards, \(resolutions) rows, \(probes) caret checks, groups \(start.duration(to: grouped)), resolution \(grouped.duration(to: .now))")
                XCTAssertEqual(groups.count, count)
                XCTAssertEqual(resolutions, expanded ? (count == 12 ? 74 : 180) : count * 2)
                XCTAssertEqual(probes, expanded ? 0 : count / 2)
                XCTAssertEqual(populated, resolutions)
            }
            let removed = layout.placed.removeLast()
            XCTAssertFalse(layout.displayGroups.flatMap(\.widgets).contains { $0.id == removed.id })
            layout.placed.append(removed)
            XCTAssertEqual(layout.displayGroups.flatMap(\.widgets).count, descriptors.count)
        }
    }

    func testTenThousandCachedFilesAndOneAppend() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var files: [JSONLScanning.DiscoveredFile] = []
        var cache: [String: JSONLScanCachedFile<Int>] = [:]
        for index in 0..<10_000 {
            let path = "/synthetic/\(index).jsonl"
            files.append(.init(path: path, size: 50, mtime: date))
            cache[path] = .init(size: 50, mtime: date, items: [index], parsedOffset: 48, tailFingerprint: 123)
        }
        let start = ContinuousClock.now
        let unchanged = JSONLScanPlan(files: files, since: date, currentCache: cache, allowsResume: true)
        print("JSONL metadata, 10000 unchanged \(start.duration(to: .now))")
        XCTAssertTrue(unchanged.toParse.isEmpty)
        XCTAssertEqual(unchanged.nextCache.count, files.count)
        files[77].size = 60
        let path = files[77].path
        let changed = JSONLScanPlan(files: files, since: date, currentCache: cache, allowsResume: true)
        XCTAssertEqual(changed.toParse.map(\.file.path), [path])
        XCTAssertEqual(changed.toParse.first?.resume?.offset, 48)
        XCTAssertEqual(changed.toParse.first?.resume?.fingerprint, 123)
        XCTAssertEqual(changed.nextCache.count, files.count - 1)
        cache[path] = .init(size: 60, mtime: date, items: [77, 78])
        let encoded = try await JSONLScanCacheUpsert.encodeChanged(paths: [path], files: cache)
        XCTAssertEqual(Array(encoded.keys), [path])
    }

    func testTenThousandFilesOnDiskAcrossRestartAndOneChange() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["HOPUSAGE_BENCHMARKS"] == "1",
            "The disk benchmark creates 10,000 logs plus their cached records in a temporary directory."
        )
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("jsonl-benchmark-\(UUID().uuidString)")
        let logs = base.appendingPathComponent("input", isDirectory: true)
        try manager.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let count = 10_000
        let input = Data("7".utf8)
        for index in 0..<count {
            try input.write(to: logs.appendingPathComponent("\(index).jsonl"))
        }
        let persistence = JSONLScanCachePersistence(
            namespace: "benchmark", schemaVersion: 1, directory: base.appendingPathComponent("cache"),
            writeDebounce: .zero
        )
        let records = JSONLScanCachePaths.recordsDirectory(persistence: persistence, identity: "home")
        func recordDates() throws -> [String: Date] {
            let urls = try manager.contentsOfDirectory(
                at: records, includingPropertiesForKeys: [.contentModificationDateKey]
            )
            var dates: [String: Date] = [:]
            for url in urls {
                let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
                dates[url.lastPathComponent] = try XCTUnwrap(values.contentModificationDate)
            }
            return dates
        }
        let trackedFile = logs.appendingPathComponent("77.jsonl")
        var trackedPath: String?
        func scan(_ scanner: IncrementalJSONLScanner<Int>, _ label: String, expectedReads: Int) async throws -> Int {
            let counter = ParseCounter()
            let start = ContinuousClock.now
            let files = JSONLScanning.jsonlFiles(under: logs)
            let found = ContinuousClock.now
            let items = await scanner.items(from: files, since: .distantPast, cacheIdentity: "home", parse: counter.parse)
            let scanned = ContinuousClock.now
            await scanner.waitForPendingWritesForTesting()
            let saved = ContinuousClock.now
            print("JSONL \(label), walk \(start.duration(to: found)), scan \(found.duration(to: scanned)), drain \(scanned.duration(to: saved)), parsed \(counter.count)")
            XCTAssertEqual(files.count, count)
            XCTAssertEqual(items?.count, count)
            XCTAssertEqual(counter.count, expectedReads)
            // The cache keys the enumerator's path. Resolving the file separately can yield
            // another spelling of the same macOS temporary directory.
            let entry = try XCTUnwrap(files.first { $0.path.hasSuffix("/77.jsonl") })
            if let trackedPath { XCTAssertEqual(entry.path, trackedPath) }
            else { trackedPath = entry.path }
            return try XCTUnwrap(items).reduce(0, +)
        }

        let cold = try await scan(IncrementalJSONLScanner(persistence: persistence), "cold", expectedReads: count)
        XCTAssertEqual(cold, 7 * count)
        let before = try recordDates()
        XCTAssertEqual(before.count, count)
        let scanner = IncrementalJSONLScanner<Int>(persistence: persistence)
        let restarted = try await scan(scanner, "disk cache", expectedReads: 0)
        XCTAssertEqual(restarted, cold)
        let unchanged = try await scan(scanner, "memory cache", expectedReads: 0)
        XCTAssertEqual(unchanged, cold)
        let path = try XCTUnwrap(trackedPath)
        let expectedRecord = JSONLScanCachePaths.recordFileName(path: path)
        XCTAssertNotNil(before[expectedRecord])
        try Data("11".utf8).write(to: trackedFile)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("11".utf8))
        let changed = try await scan(scanner, "one change", expectedReads: 1)
        XCTAssertEqual(changed, cold + 4)
        let after = try recordDates()
        XCTAssertEqual(after.count, count)
        let rewritten = after.keys.filter { after[$0] != before[$0] }
        XCTAssertEqual(rewritten, [expectedRecord])
    }

    private let rates = ModelRates(
        inputPerMillion: 1000, outputPerMillion: 3000, cacheWritePerMillion: 1000, cacheReadPerMillion: 100
    )

    func testHundredThousandEventsPreservePerRequestPricing() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let events = (0..<100_000).map { index in
            CodexLogUsageScanner.Event(
                timestamp: date.addingTimeInterval(Double(index) / 100), model: "gpt-5.2",
                input: 100, cached: 0, output: 50, reasoning: 0, total: 150, isFast: index.isMultiple(of: 2)
            )
        }
        let pricing = ModelPricing(
            supplement: PricingSupplement(), primary: PricingCatalog(entries: ["gpt-5.2": rates]), secondary: PricingCatalog()
        )
        let aggregate = {
            let history = CodexLogUsageScanner.aggregate(events: events, since: date, pricing: pricing)
            let days = history.series.daily
            XCTAssertEqual(days.reduce(0) { $0 + $1.totalTokens }, 15_000_000)
            XCTAssertEqual(days.compactMap(\.costUSD).reduce(0, +), 37_500, accuracy: 1e-6)
        }
        if ProcessInfo.processInfo.environment["HOPUSAGE_BENCHMARKS"] == "1" {
            measure(metrics: [XCTClockMetric(), XCTMemoryMetric()], block: aggregate)
        } else {
            let elapsed = ContinuousClock().measure(aggregate)
            print("Codex 100000 events \(elapsed)")
        }
    }

    func testAppendingOneEventToALargeCodexLog() async throws {
        let large = ProcessInfo.processInfo.environment["HOPUSAGE_BENCHMARKS"] == "1"
        let count = large ? 100_000 : 1_000
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = directory.appendingPathComponent("input", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = logs.appendingPathComponent("rollout.jsonl")
        let line = #"{"type":"event_msg","timestamp":"2026-01-01T00:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1,"output_tokens":2}}}}"# + "\n"
        try Data(String(repeating: line, count: count).utf8).write(to: url)
        let policy = JSONLScanCachePersistence(
            namespace: "large-rollout", schemaVersion: 1, directory: directory.appendingPathComponent("cache"),
            writeDebounce: .seconds(60)
        )
        typealias Scanner = IncrementalJSONLScanner<CodexLogUsageScanner.Event>
        let records = JSONLScanCachePaths.recordsDirectory(persistence: policy, identity: "home")
        struct Saved: Equatable {
            let time: Date
            let bytes: Int
        }
        func recordsOnDisk() throws -> [URL: Saved] {
            var result: [URL: Saved] = [:]
            for file in try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil) {
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                result[file] = Saved(time: try XCTUnwrap(info.contentModificationDate), bytes: try XCTUnwrap(info.fileSize))
            }
            return result
        }
        func scan(_ source: Scanner, _ expected: Int, _ label: String) async throws {
            let files = JSONLScanning.jsonlFiles(under: logs)
            let start = ContinuousClock.now
            let events = await source.read(from: files, since: .distantPast, cacheIdentity: "home",
                                           tailParser: CodexLogUsageScanner.tailParser)
            let parsed = ContinuousClock.now
            XCTAssertEqual(events?.chunks.map(\.count), expected == count ? [count] : [count, 1],
                           "Reading or reloading a tail must preserve the separate event buffers")
            XCTAssertEqual(events?.entries.last?.input, 1)
            await source.flushPendingWrites()
            print("JSONL growing \(label) \(expected), scan \(start.duration(to: parsed)), save \(parsed.duration(to: .now))")
        }
        let scanner = Scanner(persistence: policy)
        try await scan(scanner, count, "cold")
        let original = try recordsOnDisk()
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
        try handle.close()
        try await scan(scanner, count + 1, "append")
        let written = try recordsOnDisk().filter { original[$0.key] != $0.value }.values.reduce(0) { $0 + $1.bytes }
        let initial = original.values.reduce(0) { $0 + $1.bytes }
        print("JSONL growing record bytes cold \(initial), changed \(written)")
        XCTAssertGreaterThan(written, 0)
        XCTAssertLessThan(written, initial / 10, "Appending one event must not serialize the prefix")
        try await scan(Scanner(persistence: policy), count + 1, "relaunch")
    }

    func testColdAndWarmLookupOfOneHundredUnknownModels() {
        let entries = Dictionary(uniqueKeysWithValues: (0..<500).map { ("ai/known-\($0).1", rates) })
        let pricing = ModelPricing(
            supplement: PricingSupplement(), primary: PricingCatalog(entries: entries), secondary: PricingCatalog()
        )
        var table = CodexUsagePricing.ScanRates(pricing: pricing)
        let date = Date()
        let models = (0..<100).map { "missing-\($0)" }
        for pass in 1...2 {
            let elapsed = ContinuousClock().measure {
                for model in models { XCTAssertNil(pricing.resolve(model: model)) }
            }
            print("Pricing 100 missing models, pass \(pass) \(elapsed)")
            for model in models { XCTAssertTrue(table.quote(for: model, at: date).unknown) }
            XCTAssertEqual(table.models.count, 100)
        }
    }

    func testPreparedQuotesKeepRequestTimeBoundaries() {
        let pricing = ModelPricing(
            supplement: PricingSupplement(),
            primary: PricingCatalog(entries: ["gpt-5.6-luna": rates, "gpt-6.2-sol": rates]),
            secondary: PricingCatalog()
        )
        var table = CodexUsagePricing.ScanRates(pricing: pricing)
        let tokens = TokenBreakdown(input: 1000)
        let free = CodexUsagePricing.autoReviewFreeSince
        let model = CodexUsagePricing.autoReviewModel
        let before = free.addingTimeInterval(-1)
        XCTAssertEqual(table.quote(for: model, at: before).cost(tokens, at: before), 1)
        XCTAssertEqual(table.quote(for: model, at: free).cost(tokens, at: free), 0)
        let change = CodexUsagePricing.gpt62UltrafastSixTimesSince
        let quote = table.quote(for: "gpt-6.2-sol", at: change)
        XCTAssertEqual(quote.cost(tokens, at: change.addingTimeInterval(-1), ultrafast: true), 3)
        XCTAssertEqual(quote.cost(tokens, at: change, ultrafast: true), 6)
        XCTAssertEqual(quote.cost(tokens, at: change), 1)
        XCTAssertEqual(table.models.count, 3)
    }
}
