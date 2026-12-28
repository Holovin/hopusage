import XCTest
@testable import OpenUsage

/// Choosing a Codex Fallback Model re-prices every Codex card. Whatever is in flight at that moment, only
/// results for the current choice may be published, and no card may be skipped.
@MainActor
final class CodexFallbackRecalculationTests: XCTestCase {
    /// Reads the chosen model at the start of a fetch and reports it as the plan.
    private final class Card: ProviderRuntime {
        let provider: Provider
        let widgetDescriptors: [WidgetDescriptor] = []
        let defaults: UserDefaults
        var holdNext = false
        var failNext = false
        var gate: CheckedContinuation<Void, Never>?
        var fetched: [String] = []

        init(_ id: String, _ defaults: UserDefaults) {
            provider = Provider(id: id, displayName: id, icon: .providerMark("codex"))
            self.defaults = defaults
        }

        func hasLocalCredentials() async -> Bool { true }

        func release() {
            gate?.resume()
            gate = nil
        }

        func refresh() async -> ProviderSnapshot {
            let model = CodexFallbackModelSetting.current(defaults: defaults) ?? "none"
            fetched.append(model)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { gate = $0 }
            }
            if failNext {
                failNext = false
                return ProviderSnapshot(
                    providerID: provider.id, displayName: provider.displayName,
                    lines: [.badge(label: "Error", text: "offline", colorHex: "#ef4444")], refreshedAt: Date()
                )
            }
            return ProviderSnapshot(
                providerID: provider.id, displayName: provider.displayName, plan: model,
                lines: [.text(label: "Plan", value: model)], refreshedAt: Date()
            )
        }
    }

    private let ids = ["codex", "codex@2"]
    private let options = ["a", "b"].map { PricingFallbackOption(id: $0, title: $0) }
    private let recalculation = CodexFallbackRecalculation()
    private var defaults: UserDefaults!
    private var one: Card!
    private var two: Card!
    private var store: WidgetDataStore!
    private var published: [String] = []
    /// Parks the next read of the second card's account, where a scheduled refresh waits before it can
    /// answer from the cache.
    private var holdNextOwner = false
    private var ownerGate: CheckedContinuation<Void, Never>?

    private func makeStore(timeout: TimeInterval = 120, ttl: TimeInterval = 600, disabled: Set<String> = []) {
        let suite = "CodexFallbackRecalculationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        self.defaults = defaults
        one = Card(ids[0], defaults)
        two = Card(ids[1], defaults)
        store = WidgetDataStore(
            registry: WidgetRegistry(providers: [one.provider, two.provider], descriptors: []),
            providers: [one, two],
            cache: ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots", ttl: ttl),
            defaults: defaults,
            isProviderEnabled: { !disabled.contains($0) },
            providerRefreshTimeout: timeout,
            currentIdentityKey: { [unowned self] id in
                if id == ids[1], holdNextOwner {
                    holdNextOwner = false
                    await withCheckedContinuation { self.ownerGate = $0 }
                }
                return nil
            }
        )
        store.onRefreshOutcome = { [unowned self] id, outcome, _, _ in
            published.append("\(id)=\(outcome == .refreshed ? store.localSnapshots[id]?.plan ?? "nil" : "failed")")
        }
    }

    private func choose(_ model: String, options: [PricingFallbackOption]? = nil) -> Task<Void, Never>? {
        defaults.set(model, forKey: CodexFallbackModelSetting.key)
        return recalculation.update(
            model: model, options: options ?? self.options, dataStore: store, cardIDs: ids
        )
    }

    /// Lets queued tasks run until `condition` holds. Bounded, so a broken build fails instead of hanging.
    private func wait(_ what: String, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), what)
    }

    /// Starts a refresh of the first card and returns once it is parked mid-fetch.
    private func startHeldRefresh() async -> Task<WidgetDataStore.RefreshOutcome, Never> {
        one.holdNext = true
        let task = Task { await store.refresh(providerID: ids[0], force: true) }
        await wait("the first card's fetch starts") { one.gate != nil }
        return task
    }

    private var prices: [String?] { ids.map { store.localSnapshots[$0]?.plan } }

    func testAChangeDropsTheFetchInFlightAndDoesNotHoldBackTheOtherCard() async {
        makeStore()
        XCTAssertNil(choose(""), "None on opening has nothing to recalculate")
        XCTAssertFalse(recalculation.isApplying)
        let inFlight = await startHeldRefresh()

        let done = choose("a")
        await wait("the second card is re-priced while the first is busy") { prices[1] == "a" }
        XCTAssertTrue(recalculation.isApplying)
        one.release()
        _ = await inFlight.value
        await done?.value

        XCTAssertFalse(recalculation.isApplying)
        XCTAssertEqual(one.fetched, ["none", "a"])
        XCTAssertFalse(published.contains("codex=none"), "a fetch for the old choice was published")
        XCTAssertEqual(prices, ["a", "a"])
    }

    func testAScheduledRefreshOfALaterCardDoesNotCostItTheRecalculation() async {
        makeStore()
        _ = choose("")
        for id in ids { await store.refresh(providerID: id, force: true) }
        one.holdNext = true
        let done = choose("a")
        await wait("the first card's recalculation starts") { one.gate != nil }

        // The timed pass reaches the second card and will answer from its fresh cache.
        holdNextOwner = true
        let scheduled = Task { await store.refresh(providerID: ids[1]) }
        await wait("the scheduled refresh starts") { ownerGate != nil }
        one.release()
        await wait("the first card is re-priced") { prices[0] == "a" }
        try? await Task.sleep(for: .milliseconds(50))
        ownerGate?.resume()
        _ = await scheduled.value
        await done?.value

        XCTAssertEqual(prices, ["a", "a"])
    }

    func testChangesWhileApplyingPublishOnlyTheLastAndKeepApplying() async {
        makeStore()
        _ = choose("")
        one.holdNext = true
        let first = choose("a")
        await wait("the first change's fetch starts") { one.gate != nil }

        one.holdNext = true
        let later = [choose("b"), choose("a"), choose("b")]
        one.release()
        await first?.value
        await wait("the last change's fetch starts") { one.gate != nil }
        XCTAssertTrue(recalculation.isApplying, "an earlier change ended the last one's state")
        one.release()
        for task in later { await task?.value }

        XCTAssertFalse(recalculation.isApplying)
        XCTAssertEqual(one.fetched, ["a", "b"], "several changes share one follow-up")
        XCTAssertFalse(published.contains("codex=a"))
        XCTAssertEqual(prices, ["b", "b"])
    }

    /// Opening the settings with a saved choice changes nothing, so the fetch in flight is still right. If
    /// the extra pass then fails, a card with no earlier data keeps that result.
    func testOpeningWithASavedChoiceKeepsTheFetchInFlight() async {
        makeStore()
        defaults.set("a", forKey: CodexFallbackModelSetting.key)
        let inFlight = await startHeldRefresh()

        let done = choose("a")
        one.release()
        let outcome = await inFlight.value
        one.failNext = true
        await done?.value

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(one.fetched, ["a", "a"])
        XCTAssertEqual(prices, ["a", "a"])
    }

    func testAChangeRightAfterOpeningStillDropsTheFetchInFlight() async {
        makeStore()
        defaults.set("a", forKey: CodexFallbackModelSetting.key)
        let inFlight = await startHeldRefresh()

        let opened = choose("a")
        let changed = choose("b")
        one.release()
        let outcome = await inFlight.value
        await opened?.value
        await changed?.value

        XCTAssertEqual(outcome, .skipped)
        XCTAssertEqual(one.fetched, ["a", "b"])
        XCTAssertEqual(prices, ["b", "b"])
    }

    func testLosingTheModelsPricingDropsTheFetchInFlight() async {
        makeStore()
        one.holdNext = true
        let opened = choose("a")
        await wait("the opening fetch starts") { one.gate != nil }

        let lost = choose("a", options: [])
        XCTAssertNotNil(lost)
        one.release()
        await opened?.value
        await lost?.value

        XCTAssertEqual(one.fetched.count, 2)
        XCTAssertEqual(published.filter { $0 == "codex=a" }.count, 1)
    }

    func testAChangeClearsTheFailureBackoffAndSkipsADisabledCard() async {
        makeStore(ttl: 0, disabled: [ids[1]])
        _ = choose("")
        one.failNext = true
        await store.refresh(providerID: ids[0], force: true)
        let timed = await store.refresh(providerID: ids[0])
        XCTAssertEqual(timed, .backedOff)

        await choose("a")?.value

        XCTAssertEqual(prices, ["a", nil])
        XCTAssertEqual(two.fetched, [])
        XCTAssertFalse(recalculation.isApplying)
    }

    func testAHungCardEndsAtTheDeadline() async {
        makeStore(timeout: 0.3)
        _ = choose("")
        one.holdNext = true

        await choose("a")?.value

        XCTAssertFalse(recalculation.isApplying)
        XCTAssertNotNil(store.providerErrors[ids[0]])
        one.release()
    }
}
