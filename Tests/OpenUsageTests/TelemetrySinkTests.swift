import XCTest
@testable import OpenUsage

/// The fork does not start either service. Keep the upstream adapter's policy testable separately.
final class TelemetrySinkTests: XCTestCase {
    @MainActor
    func testDisabledForkServicesStayInert() {
        let updater = UpdaterController()
        updater.start()
        XCTAssertFalse(updater.isActive)
        XCTAssertFalse(updater.canCheckForUpdates)
        XCTAssertFalse(TelemetryConfig.isEnabled)
        XCTAssertFalse(ResetClaims.isEnabled)
        let defaults = makeScratchDefaults("DisabledForkServices")
        let providers: [ProviderRuntime] = [CodexProvider(), ClaudeProvider()]
        let registry = WidgetRegistry.from(providers)
        let layout = LayoutStore(registry: registry, defaults: defaults)
        let data = WidgetDataStore(
            registry: registry, providers: providers, cache: ProviderSnapshotCache(userDefaults: defaults),
            defaults: defaults
        )
        XCTAssertNil(AppContainer.makeTelemetry(
            registry: registry, enablement: ProviderEnablementStore(defaults: defaults),
            layout: layout, dataStore: data
        ))
        XCTAssertNil(data.onRefreshOutcome)
        XCTAssertTrue(AppContainer.makeResetClaims(providers: providers, dataStore: data).isEmpty)
    }

    func testErrorAutocaptureStaysEnabledRegardlessOfOptionalAnalytics() {
        XCTAssertTrue(
            TelemetryConfig.errorAutocaptureEnabled(optionalAnalyticsEnabled: true),
            "crash autocapture must stay on when optional analytics are enabled"
        )
        XCTAssertTrue(
            TelemetryConfig.errorAutocaptureEnabled(optionalAnalyticsEnabled: false),
            "crash autocapture must stay on when optional analytics are disabled"
        )
    }
}
