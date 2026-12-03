import XCTest
@testable import OpenUsage

/// `hopusage cursor` must not read another family's login: Codex's identity read can open its
/// Keychain item and wait on a permission dialog the user never asked for.
@MainActor
final class UsageReaderTargetedReadTests: XCTestCase {
    private final class Stub: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor]
        var refreshCount = 0

        init(_ id: String) {
            provider = Provider(id: id, displayName: id, icon: .providerMark(ProviderAccountID.family(of: id)))
            widgetDescriptors = [WidgetDescriptor.percent(id: "\(id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent")]
        }

        func hasLocalCredentials() async -> Bool { true }

        func refresh() async -> ProviderSnapshot {
            refreshCount += 1
            return ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName,
                lines: [.progress(label: "Weekly", used: 20, limit: 100, format: .percent)], refreshedAt: Date()
            )
        }
    }

    private func defaults() -> UserDefaults {
        let suite = "UsageReaderTargetedReadTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private let codexCards = ["codex": "codex-key-a", "codex@b2": "codex-key-b"]

    private func reader(_ defaults: UserDefaults, _ providers: [Stub], families: @escaping (Set<String>) -> Void) -> UsageReader {
        let keys = codexCards
        return UsageReader(userDefaults: defaults, providers: providers, assembleAccounts: { requested in
            families(requested)
            return ProviderAccountAssembly(identityKeysByCard: keys.filter { requested.contains(ProviderAccountID.family(of: $0.key)) })
        })
    }

    func testFreshCursorReadObservesNoAccountFamily() async throws {
        let defaults = defaults()
        let cursor = Stub("cursor")
        ProviderSnapshotCache(userDefaults: defaults).store(await cursor.refresh())
        cursor.refreshCount = 0
        var observed: [Set<String>] = []

        _ = try await reader(defaults, [cursor, Stub("codex")], families: { observed.append($0) }).read(providerID: "cursor")

        XCTAssertEqual(observed, [[]], "no Claude or Codex identity read for a Cursor request")
        XCTAssertEqual(cursor.refreshCount, 0, "the fresh cache answers")
    }

    func testUnknownProviderFailsWithoutObservingAccounts() async {
        var observed: [Set<String>] = []
        do {
            _ = try await reader(defaults(), [Stub("cursor"), Stub("codex")], families: { observed.append($0) })
                .read(providerID: "nope")
            XCTFail("expected unknownProvider")
        } catch UsageReaderError.unknownProvider(let id) {
            XCTAssertEqual(id, "nope")
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(observed, [[]])
    }

    func testCodexFamilyRequestObservesOnlyCodexAndRefreshesEveryCodexCard() async throws {
        let codexA = Stub("codex")
        let codexB = Stub("codex@b2")
        var observed: [Set<String>] = []

        _ = try await reader(defaults(), [Stub("cursor"), codexA, codexB], families: { observed.append($0) })
            .read(providerID: "codex")

        XCTAssertEqual(observed, [["codex"]])
        XCTAssertEqual(codexA.refreshCount, 1)
        XCTAssertEqual(codexB.refreshCount, 1)
    }

    func testFullReadStillObservesEveryFamily() async throws {
        var observed: [Set<String>] = []
        _ = try await reader(defaults(), [Stub("cursor")], families: { observed.append($0) }).read()
        XCTAssertEqual(observed, [ProviderAccountID.families])
    }
}
