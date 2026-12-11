import XCTest
@testable import OpenUsage

/// Fork: Claude's Fable limit is drawn inside the Weekly row instead of as a row of its own, and only
/// when the plan reports one.
@MainActor
final class WeeklyFableCompanionTests: XCTestCase {
    private let week: TimeInterval = 7 * 24 * 60 * 60
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private final class Runtime: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var snapshot: ProviderSnapshot
        init(provider: Provider, descriptors: [WidgetDescriptor], snapshot: ProviderSnapshot) {
            self.provider = provider
            self.widgetDescriptors = descriptors
            self.snapshot = snapshot
        }
        func refresh() async -> ProviderSnapshot { snapshot }
    }

    private final class Recorder {
        var titles: [String] = []
    }

    private func defaults(_ name: String) -> UserDefaults {
        let suite = "WeeklyFableCompanionTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func line(_ label: String, used: Double) -> MetricLine {
        .progress(label: label, used: used, limit: 100, format: .percent,
                  resetsAt: now.addingTimeInterval(week * 0.1), periodDurationMs: Int(week * 1000))
    }

    private func makeStore(
        lines: [MetricLine], name: String, settings: NotificationSettingsStore? = nil, recorder: Recorder? = nil
    ) -> (WidgetDataStore, WidgetDescriptor, Runtime) {
        let claude = ClaudeProvider()
        let provider = claude.provider
        let weekly = claude.widgetDescriptors.first { $0.id == "\(provider.id).weekly" }!
        let runtime = Runtime(
            provider: provider, descriptors: [weekly],
            snapshot: ProviderSnapshot(providerID: provider.id, displayName: provider.displayName, lines: lines)
        )
        let defaults = defaults(name)
        var settingsProvider: (@MainActor () -> NotificationSettingsStore)?
        if let settings { settingsProvider = { settings } }
        let store = WidgetDataStore(
            registry: WidgetRegistry(providers: [provider], descriptors: [weekly]),
            providers: [runtime],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: 600, now: { Date() }),
            defaults: defaults,
            isProviderEnabled: { _ in true },
            orderedDescriptors: { [weekly] },
            notificationSettings: settingsProvider,
            postNotification: { _, title, _, _ in
                recorder?.titles.append(title)
                return true
            }
        )
        return (store, weekly, runtime)
    }

    func testFableIsPartOfTheWeeklyMetric() {
        let claude = ClaudeProvider()
        let ids = claude.widgetDescriptors.map(\.id)
        XCTAssertFalse(ids.contains("claude.fable"))
        let weekly = claude.widgetDescriptors.first { $0.id == "claude.weekly" }
        XCTAssertEqual(weekly?.companions.map(\.id), ["claude.fable"])

        let registry = WidgetRegistry.from([claude])
        let exported = registry.limitDescriptorsByProvider["claude"]?.flatMap { $0.limitResources.map(\.key) } ?? []
        XCTAssertTrue(exported.contains("fable"))
    }

    func testAPlanWithFableShowsBothBars() async {
        let (store, weekly, _) = makeStore(lines: [line("Weekly", used: 5), line("Fable", used: 6)], name: "both")
        await store.refreshAll(force: true)
        let data = store.data(for: weekly)
        XCTAssertEqual(data.used, 5)
        XCTAssertEqual(data.companions.map(\.title), ["Fable"])
        XCTAssertEqual(data.companions.first?.used, 6)
    }

    func testWeeklyAndFableShareOneTooltip() async {
        let (store, weekly, _) = makeStore(lines: [line("Weekly", used: 5), line("Fable", used: 6)], name: "tooltip")
        await store.refreshAll(force: true)
        let tooltip = store.data(for: weekly).groupedMeterTooltip ?? ""
        let parts = tooltip.components(separatedBy: "\n\n")
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0].hasPrefix("Weekly: 5% used"), tooltip)
        XCTAssertTrue(parts[1].hasPrefix("Fable: 6% used"), tooltip)
    }

    func testAPlanWithoutFableShowsWeeklyAlone() async {
        let (store, weekly, _) = makeStore(lines: [line("Weekly", used: 5)], name: "alone")
        await store.refreshAll(force: true)
        XCTAssertTrue(store.data(for: weekly).companions.isEmpty)
    }

    func testFableStillAlertsOnItsOwn() async {
        let settings = NotificationSettingsStore(defaults: defaults("alerts-settings"))
        settings.underTenPercent = true
        let recorder = Recorder()
        let (store, _, runtime) = makeStore(
            lines: [line("Weekly", used: 5), line("Fable", used: 50)], name: "alerts",
            settings: settings, recorder: recorder
        )
        await store.refreshAll(force: true)
        await store.evaluateNotifications(now: now)
        XCTAssertTrue(recorder.titles.isEmpty)

        let provider = runtime.provider
        runtime.snapshot = ProviderSnapshot(
            providerID: provider.id, displayName: provider.displayName,
            lines: [line("Weekly", used: 5), line("Fable", used: 95)]
        )
        await store.refreshAll(force: true)
        await store.evaluateNotifications(now: now)
        XCTAssertEqual(recorder.titles.count, 1)
    }
}
