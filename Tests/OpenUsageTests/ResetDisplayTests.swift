import XCTest
@testable import OpenUsage

/// Covers the relative/absolute reset display: the shared `Formatters.deadlineLabel` (one helper for
/// every "<verb> + when" string), its absolute day buckets (ported from the original
/// `formatResetAbsoluteLabel`), and `WidgetData` honoring the global mode for the trailing label,
/// the opposite-format tooltip, and the "Limit in …" run-out projection.
final class ResetDisplayTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Fork regression: 24-hour times always read with a two-digit hour ("07:05", not "7:05").
    func testTwentyFourHourTimesPadTheHour() {
        let date = Calendar.current.date(bySettingHour: 7, minute: 5, second: 0, of: Date())!
        for id in ["en_US", "en_GB", "de_DE"] {
            XCTAssertEqual(TimeFormatSetting.twentyFourHour.shortTime(date, base: Locale(identifier: id)), "07:05", id)
        }
        XCTAssertEqual(TimeFormatSetting.auto.shortTime(date, base: Locale(identifier: "de_DE")), "07:05")
        XCTAssertFalse(TimeFormatSetting.twelveHour.shortTime(date, base: Locale(identifier: "en_US")).hasPrefix("0"))
    }

    func testAbsoluteLabelDayBuckets() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2024, month: 6, day: 1, hour: 12))! // noon, stable

        // Fork: an exact time has no "at".
        let laterToday = now.addingTimeInterval(2 * 3600)
        XCTAssertEqual(Formatters.resetAbsoluteLabel(at: laterToday, now: now, calendar: calendar),
                       "today \(TimeFormatSetting.current.shortTime(laterToday))")

        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!.addingTimeInterval(3600)
        XCTAssertTrue(Formatters.resetAbsoluteLabel(at: tomorrow,
                                                    now: now, calendar: calendar)!.hasPrefix("tomorrow "))

        let later = calendar.date(byAdding: .day, value: 5, to: now)!
        let label = Formatters.resetAbsoluteLabel(at: later, now: now, calendar: calendar)!
        XCTAssertTrue(label.hasSuffix(" \(TimeFormatSetting.current.shortTime(later))"))
        XCTAssertFalse(label.hasPrefix("today"))
        XCTAssertFalse(label.hasPrefix("tomorrow"))

        XCTAssertEqual(Formatters.resetAbsoluteLabel(at: now.addingTimeInterval(-1),
                                                     now: now, calendar: calendar), "soon")
    }

    func testAbsoluteLabelUsesWeekdayUnderSevenDays() throws {
        let calendar = Calendar.current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 6, day: 1, hour: 12)))
        let week = try XCTUnwrap(calendar.date(byAdding: .day, value: 7, to: now))

        func assertDay(_ date: Date, _ day: String, line: UInt = #line) {
            XCTAssertEqual(Formatters.resetAbsoluteLabel(at: date, now: now, calendar: calendar),
                           "\(day) \(TimeFormatSetting.current.shortTime(date))", line: line)
        }

        let twoDays = try XCTUnwrap(calendar.date(byAdding: .day, value: 2, to: now))
        assertDay(twoDays, twoDays.formatted(.dateTime.weekday(.abbreviated)))
        // Just under a week lands on today's weekday, which still can't be mistaken for today.
        let almostWeek = week.addingTimeInterval(-60)
        assertDay(almostWeek, almostWeek.formatted(.dateTime.weekday(.abbreviated)))
        assertDay(week, Formatters.monthDayLabel(week, calendar: calendar))
        // Fork: day first, then the month ("8 Jun"), whatever the locale's order.
        XCTAssertEqual(Formatters.monthDayLabel(week, calendar: calendar),
                       "\(calendar.component(.day, from: week)) \(week.formatted(.dateTime.month(.abbreviated)))")
        XCTAssertTrue(Formatters.monthDayLabel(week, calendar: calendar).first?.isNumber == true)
    }

    func testWidgetDataTrailingAndTooltipHonorMode() {
        var data = WidgetData(title: "Weekly", icon: .providerMark("codex"),
                              kind: .percent, used: 50, limit: 100)
        data.resetsAt = Date().addingTimeInterval(4 * 24 * 3600 + 17 * 3600) // ~4d17h out
        data.periodDurationMs = 7 * 24 * 60 * 60 * 1000
        XCTAssertTrue(data.hasResetLabel())

        data.resetDisplayMode = .relative
        XCTAssertEqual(data.boundedTrailingText()?.hasPrefix("in "), true)
        XCTAssertEqual(data.resetTooltip()?.contains(":"), true)         // opposite = absolute

        data.resetDisplayMode = .absolute
        XCTAssertEqual(data.boundedTrailingText()?.contains(":"), true)
        XCTAssertEqual(data.resetTooltip()?.hasPrefix("in "), true)      // opposite = relative
    }

    func testFreshSessionWindowShowsNotStartedAndSuppressesPacing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let period: TimeInterval = 5 * 3600
        var data = WidgetData(title: "Session", icon: .providerMark("codex"), kind: .percent, used: 0, limit: 100)
        data.sessionStartSignal = .zeroUsage
        data.periodDurationMs = Int(period * 1000)
        data.resetsAt = now.addingTimeInterval(period / 2)

        XCTAssertEqual(data.boundedTrailingText(now: now), "Not started")
        XCTAssertFalse(data.hasResetLabel(now: now))
        XCTAssertEqual(data.resetTooltip(now: now), WidgetData.freshSessionTooltip)

        data.alwaysShowPacing = true
        let state = data.meterState(now: now)
        XCTAssertEqual(state, .level(.normal))
        XCTAssertNil(state.tooltip)
        XCTAssertNil(data.paceTick(for: state, now: now))
    }

    @MainActor
    func testSessionWindowSignalIsWiredOnExactlyTheShippingSessionDescriptors() {
        // The tests around this hand-set `sessionStartSignal`, so they pin the mechanism but not the
        // wiring. This one pins the wiring: the descriptor opt-in replaced a model-level widget-ID set,
        // so a provider dropping (or spuriously gaining) the signal — or flipping which signal it uses —
        // must fail here, not ship silently. Claude and OpenCode must stay on `.missingResetDate`: both
        // report whole-percent utilization, which reads 0 for an in-flight window under 1%, so
        // `.zeroUsage` would regress #1160 on either.
        let providers: [ProviderRuntime] = [
            ClaudeProvider(), CodexProvider(), CursorProvider(),
            AntigravityProvider(), CopilotProvider(), DevinProvider(),
            GrokProvider(), OpenRouterProvider(), ZAIProvider(), OpenCodeProvider()
        ]
        let descriptors = providers.flatMap(\.widgetDescriptors)
        let signals = Dictionary(uniqueKeysWithValues: descriptors
            .compactMap { d in d.sample.sessionStartSignal.map { (d.id, $0) } })
        XCTAssertEqual(signals, ["claude.session": .missingResetDate,
                                 "antigravity.geminiPro": .zeroUsage,
                                 "antigravity.claude": .zeroUsage,
                                 "opencode.session": .missingResetDate])

        // Same wiring pin for the menu-bar tray suffix (it replaced a title-string match).
        let suffixed = descriptors.filter { $0.sample.traySuffix != nil }
        XCTAssertEqual(suffixed.map(\.id), ["claude.rateLimitResets", "codex.rateLimitResets"])
        XCTAssertEqual(suffixed.first?.sample.traySuffix, "resets")
    }

    func testMissingResetDateSignalKeepsCountdownForSubOnePercentSession() {
        // #1160: Claude reports utilization in whole percents, so an in-flight session under 1% reads
        // used == 0 — but its reset date exists precisely because the window started. The row must show
        // the normal countdown, never "Not started".
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var data = WidgetData(title: "Session", icon: .providerMark("claude"), kind: .percent, used: 0, limit: 100)
        data.sessionStartSignal = .missingResetDate
        data.periodDurationMs = 5 * 3600 * 1000
        data.resetsAt = now.addingTimeInterval(2 * 3600)

        XCTAssertFalse(data.isFreshSessionWindow(now: now))
        XCTAssertTrue(data.hasResetLabel(now: now))
        XCTAssertEqual(data.boundedTrailingText(now: now)?.hasPrefix("in "), true)

        // A genuinely fresh session carries no reset date — that is this signal's "Not started" state.
        data.resetsAt = nil
        XCTAssertTrue(data.isFreshSessionWindow(now: now))
        XCTAssertEqual(data.boundedTrailingText(now: now), "Not started")
        XCTAssertEqual(data.resetTooltip(now: now), WidgetData.freshSessionTooltip)
    }

    /// Fork: the bar tooltip leads with the metric and its used reading, then the pace projection at reset.
    func testMeterTooltipShowsUsedThenProjection() {
        let data = WidgetData(title: "Session", icon: .providerMark("claude"), kind: .percent,
                              used: 12, limit: 100, displayMode: .remaining)
        XCTAssertEqual(data.meterTooltip(for: .healthy(projectedFraction: 0.16)), "Session: 12% used\n~84% left at reset")
        XCTAssertEqual(data.meterTooltip(for: .level(.normal)), "Session: 12% used")
        XCTAssertEqual(data.meterTooltip(for: .runningOut(eta: "Limit in 3h", projectedFraction: 1.12)),
                       "Session: 12% used\nLimit in 3h\n~12% over limit at reset")
    }

    func testNonSessionWindowNeverReadsNotStarted() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let period: TimeInterval = 7 * 24 * 3600
        var data = WidgetData(title: "Weekly", icon: .providerMark("codex"), kind: .percent, used: 0, limit: 100)
        data.periodDurationMs = Int(period * 1000)
        data.resetsAt = now.addingTimeInterval(period / 2)

        XCTAssertFalse(data.isFreshSessionWindow(now: now))
        XCTAssertEqual(data.boundedTrailingText(now: now)?.hasPrefix("in "), true)
    }

    /// Fork: an unused Codex window reports a reset that moves with every refresh, so none is shown at
    /// zero. Goes through the store, which builds the row from the descriptor and the live line.
    @MainActor
    func testCodexLimitsShowNoResetTimeAtZero() async throws {
        let codex = CodexProvider()
        let hiding = codex.widgetDescriptors.filter(\.sample.hidesResetAtZero)
        XCTAssertEqual(hiding.map(\.id), ["codex.session", "codex.weekly"])

        for used in [0.0, 1.0] {
            let lines = hiding.map {
                MetricLine.progress(label: $0.metricLabel, used: used, limit: 100, format: .percent,
                                    resetsAt: Date().addingTimeInterval(5 * 3600), periodDurationMs: 5 * 3600 * 1000)
            }
            let suite = "ResetDisplayTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let store = WidgetDataStore(
                registry: WidgetRegistry(providers: [codex.provider], descriptors: hiding),
                providers: [TestProviderRuntime(
                    provider: codex.provider, descriptors: hiding,
                    snapshot: ProviderSnapshot(providerID: codex.provider.id,
                                               displayName: codex.provider.displayName, lines: lines)
                )],
                cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() }),
                defaults: defaults
            )
            await store.refreshAll()
            for descriptor in hiding {
                var data = store.data(for: descriptor)
                XCTAssertTrue(data.hasData)
                XCTAssertEqual(data.used, used)
                for mode in ResetDisplayMode.allCases {
                    data.resetDisplayMode = mode
                    XCTAssertEqual(data.boundedTrailingText() == nil, used == 0)
                    XCTAssertEqual(data.hasResetLabel(), used > 0)
                    XCTAssertEqual(data.resetTooltip() == nil, used == 0)
                }
            }
        }
    }

    func testExpiryTooltipSingleCreditFollowsTimeSetting() {
        // One reset credit: the row reads "1 available" and the hover tooltip is a single line. Relative
        // → "Reset expires in 12d 18h"; absolute → a wall-clock phrase ("Reset expires … at …").
        var data = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"),
                              kind: .count, used: 0, limit: nil)
        data.values = [MetricValue(number: 1, kind: .count, label: "available")]
        data.expiriesAt = [Date().addingTimeInterval(12 * 24 * 3600 + 18 * 3600)] // ~12d18h out

        XCTAssertEqual(data.unboundedDetail, "1 available")

        data.resetDisplayMode = .relative
        XCTAssertEqual(data.expiryTooltip, "Reset expires in 12d 18h")

        data.resetDisplayMode = .absolute
        XCTAssertEqual(data.expiryTooltip?.hasPrefix("Reset expires "), true)
        XCTAssertEqual(data.expiryTooltip?.contains(":"), true)        // wall-clock, not "in"
    }

    func testExpiryTooltipMultipleCreditsIsNumberedList() {
        // Several credits: the tooltip is a numbered list under a header, sorted soonest-first, each
        // entry following the global mode. The row itself still reads just the count.
        var data = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"),
                              kind: .count, used: 0, limit: nil)
        data.values = [MetricValue(number: 2, kind: .count, label: "available")]
        data.expiriesAt = [
            Date().addingTimeInterval(12 * 24 * 3600 + 18 * 3600), // ~12d18h
            Date().addingTimeInterval(22 * 24 * 3600 + 12 * 3600)  // ~22d12h
        ]
        data.resetDisplayMode = .relative

        XCTAssertEqual(data.unboundedDetail, "2 available")
        XCTAssertEqual(data.expiryTooltip, "Resets expire in:\n1. 12d 18h\n2. 22d 12h")
    }

    func testExpirySeverityTracksSoonestExpiry() {
        // The reset-credit dot reflects the soonest expiry: blue normally, yellow under 7 days, red under
        // 48 hours.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var data = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"),
                              kind: .count, used: 0, limit: nil)
        data.values = [MetricValue(number: 2, kind: .count, label: "available")]

        // Soonest under 48 hours -> red, even though a later credit is well outside it.
        data.expiriesAt = [
            now.addingTimeInterval(WidgetData.expiryCriticalWindow - 3600),
            now.addingTimeInterval(WidgetData.expiryWarningWindow + 10 * 24 * 3600)
        ]
        XCTAssertEqual(data.expirySeverity(now: now), .critical)

        // Under 7 days but outside 48 hours -> yellow.
        data.expiriesAt = [now.addingTimeInterval(WidgetData.expiryCriticalWindow + 3600)]
        XCTAssertEqual(data.expirySeverity(now: now), .warning)

        // Every credit comfortably outside the warning window -> blue.
        data.expiriesAt = [now.addingTimeInterval(WidgetData.expiryWarningWindow + 24 * 3600)]
        XCTAssertEqual(data.expirySeverity(now: now), .normal)

        // No expiries at all -> no dot.
        data.expiriesAt = []
        XCTAssertNil(data.expirySeverity(now: now))
    }

    /// Fork: a yellow or red dot gets the time left before it; a blue one doesn't.
    func testExpiryCountdownShowsOnlyForYellowOrRed() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var data = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"),
                              kind: .count, used: 0, limit: nil)
        data.values = [MetricValue(number: 1, kind: .count, label: "available")]

        data.expiriesAt = [now.addingTimeInterval(2 * 24 * 3600 + 21 * 3600)]
        XCTAssertEqual(data.expiryCountdown(now: now), "2d 21h")

        data.expiriesAt = [now.addingTimeInterval(5 * 3600)]
        XCTAssertEqual(data.expiryCountdown(now: now), "5h")

        data.expiriesAt = [now.addingTimeInterval(WidgetData.expiryWarningWindow + 24 * 3600)]
        XCTAssertNil(data.expiryCountdown(now: now))
    }

    func testNoExpiryTooltipWhenNoExpiries() {
        // The empty state — "0 available" — and any row without expiries carry no expiry tooltip.
        var data = WidgetData(title: "Rate Limit Resets", icon: .providerMark("codex"),
                              kind: .count, used: 0, limit: nil)
        data.values = [MetricValue(number: 0, kind: .count, label: "available")]
        XCTAssertEqual(data.unboundedDetail, "0 available")
        XCTAssertNil(data.expiryTooltip)
    }

    func testResetsPopoverEntriesAreSoonestFirstAndNumbered() {
        // The popover timeline sorts the credits soonest-first, numbers them from 1, and pairs each
        // exact expiry time with its countdown. Per-credit dot color reuses the row's severity bands.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = RateLimitResetsDetail.entries(
            from: [
                // Deliberately out of order to prove the sort.
                now.addingTimeInterval(12 * 24 * 3600 + 18 * 3600),          // ~12d18h -> blue
                now.addingTimeInterval(WidgetData.expiryCriticalWindow - 3600) // <48h  -> red, soonest
            ],
            now: now
        )

        XCTAssertEqual(entries.map(\.number), [1, 2])
        XCTAssertEqual(entries[0].severity, .critical)   // soonest sorts first
        XCTAssertEqual(entries[1].severity, .normal)
        XCTAssertEqual(entries[1].time.contains(":"), true) // exact wall-clock time leads
        XCTAssertEqual(entries[1].countdown, "12d 18h")        // countdown trails
    }

    func testResetsPopoverPastDueAndImminentEntriesReadSoonWithNoCountdown() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in [-60.0, 180.0] {
            let entries = RateLimitResetsDetail.entries(from: [now.addingTimeInterval(offset)], now: now)

            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries[0].time, "Expiring soon")
            XCTAssertNil(entries[0].countdown)
            XCTAssertEqual(entries[0].severity, .critical)
        }
    }

    func testResetsPopoverEmptyWhenNoCredits() {
        XCTAssertTrue(RateLimitResetsDetail.entries(from: [], now: Date()).isEmpty)
    }

    func testCompactDurationAlwaysShowsHoursAtDayScale() {
        // Day-scale durations always show two units so a whole-day-ish span never reads as a flat "Xd"
        // that hides the sub-day remainder. Sub-day durations are unchanged.
        XCTAssertEqual(Formatters.compactDuration(4 * 24 * 3600 + 52 * 60), "4d 0h") // 4d 52m -> "4d 0h"
        XCTAssertEqual(Formatters.compactDuration(7 * 24 * 3600), "7d 0h")            // exact week
        XCTAssertEqual(Formatters.compactDuration(9 * 24 * 3600 + 21 * 3600), "9d 21h")
        XCTAssertEqual(Formatters.compactDuration(5 * 3600), "5h")                    // sub-day unchanged
        XCTAssertEqual(Formatters.compactDuration(52 * 60), "52m")
    }

    func testResetsPopoverContentResolvesEmptyCountOnlyAndTimeline() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Zero credits -> the genuine empty state.
        XCTAssertEqual(RateLimitResetsDetail.content(count: 0, expiries: [], now: now), .empty)

        // Credits present but no expiry list (dedicated fetch unavailable -> usage-body count fallback):
        // must NOT read "no resets"; it states the count instead.
        XCTAssertEqual(
            RateLimitResetsDetail.content(count: 3, expiries: [], now: now),
            .unknownExpiries(count: 3)
        )

        // Expiries present -> the timeline.
        let expiries = [now.addingTimeInterval(4 * 24 * 3600)]
        guard case .timeline(let entries) = RateLimitResetsDetail.content(count: 1, expiries: expiries, now: now) else {
            return XCTFail("expected timeline")
        }
        XCTAssertEqual(entries.count, 1)
    }

    func testDeadlineLabelSharesFormatAcrossPrefixesAndModes() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2024, month: 6, day: 1, hour: 12))!

        XCTAssertEqual(Formatters.deadlineLabel("Runs out", at: now.addingTimeInterval(2 * 3600 + 360),
                                                mode: .relative, now: now), "Runs out in 2h 6m")
        XCTAssertTrue(Formatters.deadlineLabel("Runs out", at: now.addingTimeInterval(2 * 3600),
                                               mode: .absolute, now: now, calendar: calendar)!
            .hasPrefix("Runs out today "))
        // Imminent deadlines collapse to "soon" in both modes, same as the reset label.
        XCTAssertEqual(Formatters.deadlineLabel("Runs out", at: now.addingTimeInterval(60),
                                                mode: .relative, now: now), "Runs out soon")
        XCTAssertEqual(Formatters.deadlineLabel("Runs out", at: now.addingTimeInterval(-1),
                                                mode: .absolute, now: now, calendar: calendar), "Runs out soon")
    }

    /// The `runningOut` run-out time, present only when the bar is red and projects to run out
    /// before the reset. Evaluated against the real clock (default `now`) to match the resetsAt set
    /// from `Date()` below.
    private func runningOutEta(_ data: WidgetData) -> String? {
        if case .runningOut(let eta, _) = data.meterState() { return eta }
        return nil
    }

    func testRunningOutEtaHonorsResetDisplayMode() {
        // Halfway through a 10h window with 90/100 used → behind pace, projected run-out ~34m away,
        // safely before the reset 5h out. The label carries its own "Limit" verb (no flame in tests),
        // so the copy reads "Limit in 34m" / "Limit today at …".
        var data = WidgetData(title: "Session", icon: .providerMark("codex"),
                              kind: .percent, used: 90, limit: 100)
        data.resetsAt = Date().addingTimeInterval(5 * 3600)
        data.periodDurationMs = 10 * 3600 * 1000

        data.resetDisplayMode = .relative
        XCTAssertEqual(runningOutEta(data)?.hasPrefix("Limit in "), true) // e.g. "Limit in 34m"
        XCTAssertEqual(runningOutEta(data)?.hasSuffix("m"), true)         // compact duration like "34m"

        data.resetDisplayMode = .absolute
        // Wall-clock reading ~34m out: "Limit today at …", or "Limit tomorrow at …" when the test runs
        // near local midnight (`WidgetData` evaluates against the real clock, so the bucket can roll).
        let absolute = runningOutEta(data)
        XCTAssertEqual(absolute?.hasPrefix("Limit today ") == true
                        || absolute?.hasPrefix("Limit tomorrow ") == true, true)
    }

    func testNoResetLabelWithoutResetDate() {
        var data = WidgetData(title: "Credits", icon: .providerMark("codex"),
                              kind: .dollars, used: 12, limit: 20)
        data.resetDisplayMode = .absolute
        XCTAssertFalse(data.hasResetLabel())        // no resetsAt → not a clickable reset
        XCTAssertNil(data.resetTooltip())
        XCTAssertEqual(data.boundedTrailingText(), "$20 limit") // falls back to limit context, unflipped
    }

    /// Fork: a bar row without a title line names the metric in its headline, in both modes.
    func testTitledHeadlineNamesTheMetric() {
        XCTAssertEqual(WidgetData.headlineMetricName("Session"), "session")
        XCTAssertEqual(WidgetData.headlineMetricName("Fable"), "Fable")
        XCTAssertEqual(WidgetData.headlineMetricName("Spark Weekly"), "Spark weekly")
        XCTAssertEqual(WidgetData.headlineMetricName("Claude and GPT Weekly"), "Claude and GPT weekly")
        XCTAssertEqual(WidgetData.headlineMetricName("Total Usage"), "total usage")
        XCTAssertEqual(WidgetData.headlineMetricName("Build Models"), "Build models")
        XCTAssertEqual(WidgetData.headlineMetricName("Grok Bot"), "Grok Bot")

        var data = WidgetData(title: "Weekly", icon: .providerMark("claude"), kind: .percent, used: 12, limit: 100)
        XCTAssertEqual(data.titledHeadline, "12% weekly")
        data.displayMode = .remaining
        XCTAssertEqual(data.titledHeadline, "88% weekly")
    }
}
