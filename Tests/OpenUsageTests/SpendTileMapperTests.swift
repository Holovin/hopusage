import XCTest
@testable import OpenUsage

/// Covers `SpendTileMapper.appendTokenUsage`'s no-usage handling.
///
/// A period with no usage (an idle day the source didn't report, or a day it reported as zero) is left
/// unbacked so the tile reads "No data" rather than a fabricated "$0.00 · 0 tokens" that contradicts a
/// live Session/Weekly meter proving otherwise. This holds for every source — the Claude/Codex/Grok
/// log scanners, Cursor's usage history — with no per-source branching. The Usage Trend is unaffected; it
/// still zero-fills the window (see `UsageTrendTests`).
final class SpendTileMapperTests: XCTestCase {
    func testCombinedProjectionUsesFirstDayForTileAndAllMatchesForTotalAndTrend() throws {
        let history = ProviderUsageHistory(series: DailyUsageSeries(daily: [
            DailyUsageEntry(date: "20260626", totalTokens: 7, costUSD: nil),
            DailyUsageEntry(date: "2026-06-26", totalTokens: 9, costUSD: 0),
            DailyUsageEntry(date: "2026-06-25", totalTokens: 0, costUSD: 0),
            DailyUsageEntry(date: "20260625", totalTokens: 4, costUSD: nil),
            DailyUsageEntry(date: "2026-05-01", totalTokens: 999, costUSD: 42)
        ]))
        var lines: [MetricLine] = []
        SpendTileMapper.appendHistory(history, to: &lines, now: day(2026, 6, 26), note: "logs")
        XCTAssertEqual(values(lines, "Today"), [MetricValue(number: 7, kind: .count, label: "tokens")])
        XCTAssertNil(line(lines, "Yesterday"))
        XCTAssertEqual(values(lines, "Last 30 Days")?.map(\.number), [0, 20])
        guard case .chart(_, let points, let note) = lines.last else { return XCTFail("Missing chart") }
        XCTAssertEqual(points.count, 30)
        XCTAssertEqual(points.suffix(2).map(\.value), [4, 16])
        XCTAssertEqual(note, "logs")
    }

    func testIdleRecentDaysLeftUnbacked() {
        // The source's last reported day is 3 days before today: today and yesterday are idle.
        let lines = mappedLines(series([("2026-06-22", 5_000), ("2026-06-23", 7_000)]))

        XCTAssertNil(line(lines, "Today"), "an idle today is left unbacked → tile reads No data")
        XCTAssertNil(line(lines, "Yesterday"), "ditto yesterday — not a fabricated $0.00")
        XCTAssertNotNil(line(lines, "Last 30 Days"), "the 30-day total still renders")
    }

    func testInRangeIdleDayAlsoLeftUnbacked() {
        // Used today and two days ago but not yesterday: a zero-token yesterday is "No data" too, not a
        // measured $0.00 — the branch between "absent" and "in-range zero" is gone. (Tokens-only rows
        // carry no cost — these series have costUSD nil — so a used day shows just its token count.)
        let lines = mappedLines(series([("2026-06-24", 9_000), ("2026-06-26", 3_000)]))

        XCTAssertEqual(values(lines, "Today"), [MetricValue(number: 3_000, kind: .count, label: "tokens")])
        XCTAssertNil(line(lines, "Yesterday"), "an idle in-range day is No data, not $0.00 · 0 tokens")
    }

    func testEmptySeriesLeavesAllTilesUnbacked() {
        // The source ran but found nothing in the whole window (e.g. a brand-new user): every period is
        // idle, so nothing is appended and all three tiles read "No data".
        let cases: [[DailyUsageEntry]] = [
            [],
            [DailyUsageEntry(date: "2026-06-25", totalTokens: 0, costUSD: nil)]
        ]

        for daily in cases {
            XCTAssertTrue(mappedLines(daily).isEmpty, "an all-zero window appends no spend tiles")
        }
    }

    func testUsedDayRendersItsValues() {
        // A day with real usage renders its token count (and cost, when the source prices it).
        let lines = mappedLines([
            DailyUsageEntry(date: "2026-06-26", totalTokens: 12_000, costUSD: 1.50)
        ])

        XCTAssertEqual(values(lines, "Today"),
                       [MetricValue(number: 1.50, kind: .dollars, estimated: true),
                        MetricValue(number: 12_000, kind: .count, label: "tokens")])
    }

    func testSingleModelPeriodStillGetsModelBreakdown() throws {
        let model = ModelUsageEntry(model: "gpt-5.5", totalTokens: 300, costUSD: 3)
        let lines = mappedLines(
            [DailyUsageEntry(date: "2026-06-26", totalTokens: 300, costUSD: 3)],
            models: [DailyModelUsageEntry(date: "2026-06-26", models: [model])]
        )

        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(breakdown.totalTokens, 300)
        XCTAssertEqual(breakdown.totalCostUSD, 3)
        XCTAssertEqual(breakdown.models, [model])
    }

    func testModelBreakdownISODateMatchesLocalPeriodDay() throws {
        let now = day(2026, 6, 26)
        let localStart = Calendar.current.startOfDay(for: now)

        let lines = mappedLines(
            [DailyUsageEntry(date: dayKey(now), totalTokens: 300, costUSD: 3)],
            models: [DailyModelUsageEntry(date: isoString(localStart), models: [
                ModelUsageEntry(model: "gpt-5.5", totalTokens: 300, costUSD: 3)
            ])],
            now: now
        )

        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(breakdown.models.map(\.model), ["gpt-5.5"])
    }

    func testModelBreakdownScopesTodayYesterdayAndLast30() throws {
        let lines = mappedLines(
            [
                DailyUsageEntry(date: "2026-06-26", totalTokens: 300, costUSD: 3),
                DailyUsageEntry(date: "2026-06-25", totalTokens: 700, costUSD: 7)
            ],
            models: [
                DailyModelUsageEntry(date: "2026-06-26", models: [
                    ModelUsageEntry(model: "alpha", totalTokens: 100, costUSD: 1),
                    ModelUsageEntry(model: "beta", totalTokens: 200, costUSD: 2)
                ]),
                DailyModelUsageEntry(date: "2026-06-25", models: [
                    ModelUsageEntry(model: "alpha", totalTokens: 300, costUSD: 3),
                    ModelUsageEntry(model: "gamma", totalTokens: 400, costUSD: 4)
                ])
            ]
        )

        let today = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(today.totalTokens, 300)
        XCTAssertEqual(today.totalCostUSD, 3)
        XCTAssertEqual(today.models.map(\.model), ["beta", "alpha"])

        let yesterday = try XCTUnwrap(modelBreakdown(lines, "Yesterday"))
        XCTAssertEqual(yesterday.models.map(\.model), ["gamma", "alpha"])

        let last30 = try XCTUnwrap(modelBreakdown(lines, "Last 30 Days"))
        XCTAssertEqual(last30.totalTokens, 1000)
        XCTAssertEqual(last30.totalCostUSD, 10)
        XCTAssertEqual(last30.models.map(\.model), ["alpha", "gamma", "beta"])
        XCTAssertEqual(last30.sourceNote, "From test logs")
        XCTAssertEqual(values(lines, "Last 30 Days"), [
            MetricValue(number: 10, kind: .dollars, estimated: true),
            MetricValue(number: 1000, kind: .count, label: "tokens")
        ])
    }

    func testModelBreakdownSortsFoldsOtherAndKeepsUnpricedNamed() throws {
        let lines = mappedLines(
            [DailyUsageEntry(date: "2026-06-26", totalTokens: 3_700, costUSD: 49)],
            models: [DailyModelUsageEntry(date: "2026-06-26", models: [
                ModelUsageEntry(model: "alpha", totalTokens: 100, costUSD: 10),
                ModelUsageEntry(model: "beta", totalTokens: 200, costUSD: 9),
                ModelUsageEntry(model: "aardvark", totalTokens: 300, costUSD: 9),
                ModelUsageEntry(model: "delta", totalTokens: 400, costUSD: 7),
                ModelUsageEntry(model: "epsilon", totalTokens: 500, costUSD: 6),
                ModelUsageEntry(model: "zeta", totalTokens: 600, costUSD: 5),
                ModelUsageEntry(model: "eta", totalTokens: 700, costUSD: 3),
                ModelUsageEntry(model: "mystery", totalTokens: 900, costUSD: nil)
            ])]
        )

        // The unpriced "mystery" puts the whole list on token shares (the basis the panel's percent
        // labels use), so "alpha" — top spend but only 100 of 3,700 tokens (~3%) — folds into Other
        // along with over-the-cap "eta". The sort still ranks by cost first.
        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(
            breakdown.models.map(\.model),
            ["aardvark", "beta", "delta", "epsilon", "zeta", "mystery", "Other"]
        )
        let other = try XCTUnwrap(breakdown.models.first { $0.model == "Other" })
        XCTAssertEqual(other.totalTokens, 800)
        XCTAssertEqual(other.costUSD, 13)
        XCTAssertEqual(other.variants?.map(\.model), ["alpha", "eta"],
                       "the Other row's tooltip lists the folded models, largest spend first")
        XCTAssertNil(breakdown.models.first { $0.model == "mystery" }?.costUSD)
    }

    func testModelBreakdownFoldsSubFivePercentModelsIntoOther() throws {
        let lines = mappedLines(
            [DailyUsageEntry(date: "2026-06-26", totalTokens: 1_000, costUSD: 100)],
            models: [DailyModelUsageEntry(date: "2026-06-26", models: [
                ModelUsageEntry(model: "big", totalTokens: 700, costUSD: 90),
                ModelUsageEntry(model: "mid", totalTokens: 200, costUSD: 6),
                ModelUsageEntry(model: "tiny", totalTokens: 100, costUSD: 4)
            ])]
        )

        // All priced → cost shares: 90% / 6% / 4%. "tiny" is under the 5% floor and folds into Other
        // even though the named-model cap has room.
        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(breakdown.models.map(\.model), ["big", "mid", "Other"])
        let other = try XCTUnwrap(breakdown.models.first { $0.model == "Other" })
        XCTAssertEqual(other.costUSD, 4)
        XCTAssertEqual(other.variants?.map(\.model), ["tiny"])
    }

    func testModelBreakdownFoldsUnattributedIntoOtherRegardlessOfSize() throws {
        let lines = mappedLines(
            [DailyUsageEntry(date: "2026-06-26", totalTokens: 1_000, costUSD: 6)],
            models: [DailyModelUsageEntry(date: "2026-06-26", models: [
                ModelUsageEntry(model: "grok-build", totalTokens: 600, costUSD: 6),
                // 40% of tokens — well above the 5% floor, still folds.
                ModelUsageEntry(model: ModelUsageEntry.unattributedModelName, totalTokens: 400, costUSD: nil)
            ])]
        )

        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(breakdown.models.map(\.model), ["grok-build", "Other"],
                       "unattributed tokens read as Other, never as their own row")
        let other = try XCTUnwrap(breakdown.models.first { $0.model == "Other" })
        XCTAssertEqual(other.totalTokens, 400)
        XCTAssertNil(other.costUSD)
    }

    func testModelBreakdownGroupsCaseInsensitivelyAndKeepsDominantSpelling() throws {
        let lines = mappedLines(
            [DailyUsageEntry(date: "2026-06-26", totalTokens: 400, costUSD: 4)],
            models: [DailyModelUsageEntry(date: "2026-06-26", models: [
                ModelUsageEntry(model: "GLM-5.2", totalTokens: 100, costUSD: 1),
                ModelUsageEntry(model: "glm-5.2", totalTokens: 300, costUSD: 3)
            ])]
        )

        let breakdown = try XCTUnwrap(modelBreakdown(lines, "Today"))
        XCTAssertEqual(breakdown.models.map(\.model), ["glm-5.2"],
                       "case variants collapse into one row titled with the dominant spelling")
        let merged = breakdown.models[0]
        XCTAssertEqual(merged.totalTokens, 400)
        XCTAssertEqual(merged.costUSD, 4)
        XCTAssertNil(merged.variants, "casing differences are not a real breakdown")
    }

    func testModelBreakdownMergesVariantsAcrossDays() throws {
        let lines = mappedLines(
            [
                DailyUsageEntry(date: "2026-06-26", totalTokens: 300, costUSD: 3),
                DailyUsageEntry(date: "2026-06-25", totalTokens: 400, costUSD: 4)
            ],
            models: [
                DailyModelUsageEntry(date: "2026-06-26", models: [
                    ModelUsageEntry(model: "opus", totalTokens: 300, costUSD: 3, variants: [
                        ModelUsageVariant(model: "opus-thinking-max", totalTokens: 300, costUSD: 3)
                    ])
                ]),
                DailyModelUsageEntry(date: "2026-06-25", models: [
                    ModelUsageEntry(model: "opus", totalTokens: 400, costUSD: 4, variants: [
                        ModelUsageVariant(model: "opus-thinking-max", totalTokens: 100, costUSD: 1),
                        ModelUsageVariant(model: "opus-thinking-high", totalTokens: 300, costUSD: 3)
                    ])
                ])
            ]
        )

        let last30 = try XCTUnwrap(modelBreakdown(lines, "Last 30 Days"))
        let opus = try XCTUnwrap(last30.models.first { $0.model == "opus" })
        XCTAssertEqual(opus.totalTokens, 700)
        XCTAssertEqual(opus.costUSD, 7)
        XCTAssertEqual(opus.variants?.map(\.model), ["opus-thinking-max", "opus-thinking-high"],
                       "the same slug merges into one line across the period's days")
        XCTAssertEqual(opus.variants?.map(\.costUSD), [4, 3])
        XCTAssertEqual(opus.variants?.map(\.totalTokens), [400, 300])
    }

    // MARK: - Helpers

    private func series(_ days: [(String, Int)]) -> [DailyUsageEntry] {
        days.map { DailyUsageEntry(date: $0.0, totalTokens: $0.1, costUSD: nil) }
    }

    private func mappedLines(
        _ daily: [DailyUsageEntry],
        models: [DailyModelUsageEntry] = [],
        now: Date? = nil
    ) -> [MetricLine] {
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(
            DailyUsageSeries(daily: daily),
            to: &lines,
            now: now ?? day(2026, 6, 26),
            modelUsage: models.isEmpty ? nil : ModelUsageSeries(daily: models),
            modelSourceNote: "From test logs"
        )
        return lines
    }

    /// A fixed instant at midday in the current calendar, so `dayKey(from:)` and the hyphenated input
    /// dates line up regardless of the test machine's clock.
    private func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func dayKey(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private func line(_ lines: [MetricLine], _ label: String) -> MetricLine? {
        lines.first { $0.label == label }
    }

    private func values(_ lines: [MetricLine], _ label: String) -> [MetricValue]? {
        guard case .values(_, let values, _, _, _, _) = line(lines, label) else { return nil }
        return values
    }

    private func modelBreakdown(_ lines: [MetricLine], _ label: String) -> ModelUsageBreakdown? {
        guard case .values(_, _, _, _, _, let breakdown) = line(lines, label) else { return nil }
        return breakdown
    }
}

/// Last-good history is carried across scanner misses, so after midnight it can still hold a day that
/// has just left the window. Totals, models, warnings and bars must only count the current window.
final class SpendTileWindowTests: XCTestCase {
    private let calendar = Calendar.current

    private func key(_ daysAgo: Int, from now: Date) -> String {
        DailyUsageAccumulator.dayKey(from: calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!)
    }

    func testDaysThatLeftTheWindowAreNotCountedAfterMidnight() throws {
        // Rendered yesterday evening; the scanner is unavailable today, so the same history is reused.
        let now = Date()
        let oldest = key(UsageHistoryWindow.previousDays + 1, from: now) // in yesterday's window, out of today's
        let recent = key(1, from: now)
        let history = DailyUsageSeries(daily: [
            DailyUsageEntry(date: oldest, totalTokens: 9_000, costUSD: 90),
            DailyUsageEntry(date: recent, totalTokens: 1_000, costUSD: 10),
        ])
        let models = ModelUsageSeries(daily: [
            DailyModelUsageEntry(date: oldest, models: [ModelUsageEntry(model: "gone-model", totalTokens: 9_000, costUSD: 90)]),
            DailyModelUsageEntry(date: recent, models: [ModelUsageEntry(model: "kept-model", totalTokens: 1_000, costUSD: 10)]),
        ])
        var lines: [MetricLine] = []

        SpendTileMapper.appendTokenUsage(
            history, to: &lines, now: now, estimated: true,
            unknownModelsByDay: [oldest: ["gone-model"]],
            modelUsage: models, modelSourceNote: "note",
            fallbackPricingModelsByDay: [oldest: ["gone-model"]]
        )
        SpendTileMapper.appendUsageTrend(history, to: &lines, now: now, note: "note")

        guard case .values(_, let values, _, _, let unknown, let breakdown)? = lines.first(where: { $0.label == "Last 30 Days" }) else {
            return XCTFail("expected Last 30 Days")
        }
        XCTAssertEqual(values.first { $0.kind == .dollars }?.number, 10)
        XCTAssertEqual(values.first { $0.kind == .count }?.number, 1_000)
        XCTAssertEqual(unknown, [], "an unknown model from a day outside the window is not warned about")
        XCTAssertEqual(breakdown?.models.map(\.model), ["kept-model"])
        guard case .chart(_, let points, _)? = lines.first(where: { $0.label == "Usage Trend" }) else {
            return XCTFail("expected Usage Trend")
        }
        XCTAssertEqual(points.reduce(0) { $0 + $1.value }, 1_000)
    }
}

/// Re-review of item 12: history that only has days before the window must not draw a chart of zero bars.
final class UsageTrendStaleHistoryTests: XCTestCase {
    func testOnlyDaysBeforeTheWindowLeaveNoChart() {
        let now = Date()
        let stale = DailyUsageAccumulator.dayKey(from: now.addingTimeInterval(-40 * 86_400))
        var lines: [MetricLine] = []

        SpendTileMapper.appendUsageTrend(
            DailyUsageSeries(daily: [DailyUsageEntry(date: stale, totalTokens: 5_000, costUSD: 1)]),
            to: &lines, now: now, note: "note"
        )

        XCTAssertTrue(lines.isEmpty, "a window with no usage shows No data, not 30 empty bars")
    }
}

/// Owner decision on the 30/31 window: "Last 30 Days" and Usage Trend cover exactly 30 calendar days,
/// today included. The day 30 days back is already outside.
final class UsageHistoryWindowLengthTests: XCTestCase {
    private func key(_ daysBack: Int, from now: Date) -> String {
        DailyUsageAccumulator.dayKey(from: Calendar.current.date(byAdding: .day, value: -daysBack, to: now)!)
    }

    func testWindowIsThirtyDaysIncludingToday() {
        let now = Date()
        let window = UsageHistoryWindow.dayKeys(through: now)
        XCTAssertEqual(window.count, 30)
        XCTAssertTrue(window.contains(key(0, from: now)))
        XCTAssertTrue(window.contains(key(29, from: now)))
        XCTAssertFalse(window.contains(key(30, from: now)))
    }

    func testLast30DaysAndTrendLeaveOutTheDayThirtyDaysBack() {
        let now = Date()
        let series = DailyUsageSeries(daily: [
            DailyUsageEntry(date: key(29, from: now), totalTokens: 100, costUSD: 1),
            DailyUsageEntry(date: key(30, from: now), totalTokens: 5_000, costUSD: 50),
        ])
        var lines: [MetricLine] = []
        SpendTileMapper.appendTokenUsage(series, to: &lines, now: now)
        SpendTileMapper.appendUsageTrend(series, to: &lines, now: now, note: "note")

        guard case .values(_, let values, _, _, _, _)? = lines.first(where: { $0.label == "Last 30 Days" }) else {
            return XCTFail("expected Last 30 Days")
        }
        XCTAssertEqual(values.first { $0.kind == .count }?.number, 100)
        guard case .chart(_, let points, _)? = lines.first(where: { $0.label == "Usage Trend" }) else {
            return XCTFail("expected Usage Trend")
        }
        XCTAssertEqual(points.count, 30)
        XCTAssertEqual(points.reduce(0) { $0 + $1.value }, 100)
    }
}
