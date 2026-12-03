import XCTest
@testable import OpenUsage

/// Fork: iCloud Sync is switched off in this build. The app's store must not read or create the sync
/// device ID in Keychain, nor load, write, or delete iCloud documents — also for a saved "on" choice.
@MainActor
final class ICloudForkSwitchTests: XCTestCase {
    private final class SpyDeviceIDStore: ICloudDeviceIDStoring, @unchecked Sendable {
        var reads = 0
        var writes = 0
        func readDeviceID() throws -> String? { reads += 1; return nil }
        func writeDeviceID(_ deviceID: String) throws { writes += 1 }
    }

    private actor SpyFileStore: UsageHistoryFileStoring {
        var calls: [String] = []
        func loadDocuments() async throws -> UsageHistoryLoadResult {
            calls.append("load")
            return UsageHistoryLoadResult(documents: [], invalidFileMessages: [])
        }
        func write(_ document: UsageHistoryDocument) async throws { calls.append("write") }
        func delete(deviceID: String) async throws { calls.append("delete") }
    }

    private func check(savedEnabled: Bool) async throws {
        XCTAssertFalse(ICloudUsageSyncStore.isAvailableInThisBuild, "precondition: the fork switch is off")
        let suite = "ICloudForkSwitchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(savedEnabled, forKey: "openusage.icloudSync.enabled.v1")
        let dataStore = WidgetDataStore(
            registry: WidgetRegistry(providers: [], descriptors: []), providers: [],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "s"), defaults: defaults
        )
        let keychain = SpyDeviceIDStore()
        let files = SpyFileStore()

        let sync = ICloudUsageSyncStore.forApp(dataStore: dataStore, defaults: defaults, fileStore: files, deviceIDStore: keychain)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(sync.enabled)
        XCTAssertEqual(keychain.reads + keychain.writes, 0, "no Keychain access")
        XCTAssertNil(defaults.string(forKey: "openusage.icloudSync.deviceID.v1"), "no device ID created")
        let calls = await files.calls
        XCTAssertEqual(calls, [], "no iCloud access")
    }

    func testSavedOnChoiceStaysOffWithoutTouchingKeychainOrICloud() async throws {
        try await check(savedEnabled: true)
    }

    func testSavedOffChoiceStaysOffWithoutTouchingKeychainOrICloud() async throws {
        try await check(savedEnabled: false)
    }
}
