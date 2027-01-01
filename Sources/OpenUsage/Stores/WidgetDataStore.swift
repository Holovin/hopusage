import Foundation
import Observation

/// A compact staleness hint for a provider's on-screen snapshot. `label` is a short, fixed word
/// ("Outdated") that stays narrow next to long plan names like "Super Grok Heavy", while the precise
/// age lives in `tooltip` ("Last updated 3h 12m ago"), revealed on hover.
struct StalenessHint: Equatable {
    let label: String
    let tooltip: String
}

@MainActor
@Observable
final class WidgetDataStore {
    // Immutable inputs are shared by the refresh, history and notification extensions.
    let registry: WidgetRegistry
    let providersByID: [String: ProviderRuntime]
    let cache: ProviderSnapshotCache
    private let defaults: UserDefaults
    /// Whether a provider is currently enabled. Injected so the store consults the single
    /// `ProviderEnablementStore` without owning it; defaults to "all enabled" for tests and previews.
    let isProviderEnabled: @MainActor (String) -> Bool
    /// The user's widget order (already enablement-filtered) that drives the menu-bar value. Injected
    /// so the store reads `LayoutStore.visiblePlaced` without owning it; defaults to registry order.
    let orderedDescriptors: @MainActor () -> [WidgetDescriptor]
    let shownDescriptors: @MainActor (String) -> [WidgetDescriptor]
    /// Clock for the failure-backoff window. Injected so tests can advance time deterministically.
    let now: () -> Date
    /// Monotonic clock for refresh durations, kept separate from wall time so a clock adjustment cannot
    /// produce a negative or wildly inflated provider timing. Tests inject exact ticks.
    let monotonicNow: () -> TimeInterval
    let slowProviderRefreshThreshold: TimeInterval
    /// See `defaultProviderRefreshTimeout`. Injected so tests can drive the deadline in milliseconds.
    let providerRefreshTimeout: TimeInterval
    /// Quota-notification preferences (three independent triggers). Injected; `nil` disables
    /// notifications entirely (tests and previews that don't wire it).
    let notificationSettings: (@MainActor () -> NotificationSettingsStore)?
    /// Card id → the account identity currently signed in there, resolved once at launch by
    /// `ProviderAccountAssembly`. Drives the snapshot cache's account stamp: writes record the
    /// producer, and launch loads only paint an entry whose stamp matches. A card absent here has an
    /// unresolved identity this launch (or isn't account-aware) — its cache behaves as it always did.
    let providerIdentityKeys: [String: String]
    /// Re-reads which account a card is signed in as right now. The launch-resolved
    /// `providerIdentityKeys` go stale when the user switches accounts at the same home while the app
    /// runs; resolving the owner before and after each fetch stamps a write with the account that was
    /// actually current, and drops a result whose owner changed while it was in flight. `nil` (tests,
    /// previews) keeps the launch identity.
    let currentIdentityKey: (@MainActor (String) async -> String?)?
    /// Where a fired milestone is delivered: `(idPrefix, title, subtitle, body) -> Bool`. The Bool is
    /// whether it was actually delivered (authorized + scheduled); on false the caller leaves the
    /// milestone un-marked so it retries next pass. Injected so tests can record posts without a live
    /// notification center; defaults to the shared `AppNotifications`.
    let postNotification: @MainActor (String, String, String, String) async -> Bool

    /// Fork: early server resets the user hasn't seen yet, fed by every reading. `nil` (the CLI, tests,
    /// previews) tracks nothing.
    let resetNotices: ResetNoticeStore?

    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let alwaysShowPacingKey = "alwaysShowPacing"

    /// Fork defaults for Usage Display: Used, Exact Time, and pacing always shown. The original starts
    /// with Left, Countdown, and pacing only near a limit.
    static let defaultMeterStyle: WidgetDisplayMode = .used
    static let defaultResetDisplayMode: ResetDisplayMode = .absolute
    static let defaultAlwaysShowPacing = true
    /// How long a provider that just failed is skipped before the loop will probe it again. A failed
    /// refresh isn't cached, so — unlike a success, which the snapshot cache gates for an interval —
    /// nothing else stops the loop from re-probing a broken provider (logged-out Devin/Grok especially)
    /// on every wake, spawning subprocesses and network calls in a tight loop. This negative-cache caps a
    /// failing provider to one probe per window. Shorter than the refresh interval, so the normal
    /// 5-minute heartbeat always retries; it only suppresses the sub-interval re-probes a wake burst
    /// would cause. The manual `force` refresh (⌘R) always bypasses it.
    static let failureRetryBackoff: TimeInterval = 60
    static let defaultSlowProviderRefreshThreshold: TimeInterval = 10
    /// Hard deadline for a single provider's `refresh()` call. If the provider hasn't returned by then
    /// the refresh is cancelled, the spinner stops, and the failure is surfaced like any other error.
    ///
    /// This is a last-resort backstop for a provider that hangs (a subprocess that never exits, a
    /// credential read that blocks) — not a latency budget. It must therefore sit well above the sum of
    /// the per-request timeouts a healthy provider can legitimately spend, or a slow network would turn
    /// working providers into errors. Cursor can rotate credentials, retry usage, resolve the plan,
    /// choose a fallback, and then load history. On its primary path, credit grants, Stripe balance
    /// and Grok Bot overlap. Shorter delays are reported by the slow-provider threshold.
    static let defaultProviderRefreshTimeout: TimeInterval = 120

    /// Rendered snapshots consumed by every UI/API surface. Equal to `localSnapshots` when iCloud sync
    /// is off; machine-local history rows are rebuilt from the union while sync is on.
    var snapshots: [String: ProviderSnapshot] = [:]
    /// Last-good snapshots produced on this Mac. These alone are cached and exported to iCloud, so a
    /// peer contribution can never echo back out and multiply on the next device.
    private(set) var localSnapshots: [String: ProviderSnapshot] = [:]
    /// Keep ownership next to the reading actually on screen. A background merge can learn a
    /// different login's stamp before the dashboard is allowed to adopt that login's snapshot.
    @ObservationIgnored private(set) var localSnapshotOwners: [String: String] = [:]
    @ObservationIgnored private(set) var localSnapshotRevisions: [String: String] = [:]
    var refreshingProviderIDs: Set<String> = []
    @ObservationIgnored let refreshState = RefreshState()
    /// Wall-clock time the most recent full refresh pass finished (timed or manual). The footer's
    /// countdown uses `nextScheduledRefreshAt`, and this only as its fallback before the loop's first
    /// sleep. `nil` until the first pass completes.
    var lastRefreshAt: Date?
    /// When the periodic loop will run its next pass, stamped by the loop itself right before it
    /// sleeps. A manual refresh doesn't move it, so the footer never promises a later pass than the
    /// one actually scheduled.
    var nextScheduledRefreshAt: Date?
    /// Latest refresh error per provider (e.g. "Not logged in. Run `codex` to authenticate."). Set when
    /// a refresh comes back as an error snapshot, cleared on the next successful one. The dashboard
    /// renders it as a warning indicator beside the provider name; the last good snapshot keeps
    /// displaying (stale-while-revalidate) instead of being replaced by dead "No data" rows.
    var providerErrors: [String: String] = [:]


    /// Owns the quota pace-notification subsystem (dedup state, fire/deliver decision, trace). This store
    /// just gathers each pass's enabled bounded metrics and delegates.
    @ObservationIgnored let notificationEvaluator = QuotaNotificationEvaluator()

    /// Telemetry hook wired by `AppContainer`. Invoked once per *real* provider fetch — `.refreshed` or
    /// `.failed` only, never the cache-hit/skip/backoff outcomes that the 5-minute timer produces in
    /// bulk — so the recorder can roll daily usage and error counts up into one event per provider per
    /// day. `nil` (and so a no-op) in tests and previews. Not observable UI state.
    @ObservationIgnored var onRefreshOutcome: (@MainActor (String, RefreshOutcome, ErrorCategory?, Bool) -> Void)?
    /// Wired by `ICloudUsageSyncStore`; debounced there so a concurrent provider batch produces one file.
    @ObservationIgnored var onLocalHistoryChanged: (@MainActor () -> Void)?
    @ObservationIgnored var peerHistoryDocuments: [UsageHistoryDocument] = []

    /// Global meter style: whether every bounded tile (and the menu-bar value) renders as "used" or
    /// "left/remaining". Persisted so the choice survives relaunch; defaults to `.remaining`.
    var meterStyle: WidgetDisplayMode {
        didSet { defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey) }
    }

    /// Global reset-countdown format: relative ("Resets in 4d 17h") or absolute ("Resets tomorrow at
    /// 9:00 AM"). Persisted across relaunch; defaults to `.relative`. Toggled by clicking a reset label.
    var resetDisplayMode: ResetDisplayMode {
        didSet { defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey) }
    }

    /// Global "always show pacing" opt-in: when on, on-track rows surface their pace projection (the
    /// blue/healthy row gains its "~N% left at reset" copy + an even-pace tick, the amber tick switches
    /// to the same even-pace line). Persisted across relaunch; defaults to `false` (every row unchanged).
    var alwaysShowPacing: Bool {
        didSet { defaults.set(alwaysShowPacing, forKey: Self.alwaysShowPacingKey) }
    }

    /// Restores the Usage Display preferences (meter style, reset-time format, always-show-pacing) to
    /// their defaults — the Settings "Reset All Settings" path. Cached usage snapshots are data, not
    /// settings, and stay untouched.
    func resetDisplaySettings() {
        meterStyle = Self.defaultMeterStyle
        resetDisplayMode = Self.defaultResetDisplayMode
        alwaysShowPacing = Self.defaultAlwaysShowPacing
    }

    init(
        registry: WidgetRegistry,
        providers: [ProviderRuntime],
        cache: ProviderSnapshotCache = ProviderSnapshotCache(),
        defaults: UserDefaults = .standard,
        isProviderEnabled: @escaping @MainActor (String) -> Bool = { _ in true },
        orderedDescriptors: (@MainActor () -> [WidgetDescriptor])? = nil,
        shownDescriptors: (@MainActor (String) -> [WidgetDescriptor])? = nil,
        now: @escaping () -> Date = Date.init,
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        slowProviderRefreshThreshold: TimeInterval = WidgetDataStore.defaultSlowProviderRefreshThreshold,
        providerRefreshTimeout: TimeInterval = WidgetDataStore.defaultProviderRefreshTimeout,
        notificationSettings: (@MainActor () -> NotificationSettingsStore)? = nil,
        postNotification: (@MainActor (String, String, String, String) async -> Bool)? = nil,
        providerIdentityKeys: [String: String] = [:],
        currentIdentityKey: (@MainActor (String) async -> String?)? = nil,
        resetNotices: ResetNoticeStore? = nil
    ) {
        precondition(slowProviderRefreshThreshold >= 0)
        precondition(providerRefreshTimeout > 0)
        self.registry = registry
        self.providersByID = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider.id, $0) })
        self.cache = cache
        self.defaults = defaults
        self.isProviderEnabled = isProviderEnabled
        let ordered = orderedDescriptors ?? { registry.descriptors }
        self.orderedDescriptors = ordered
        self.shownDescriptors = shownDescriptors ?? { id in ordered().filter { $0.providerID == id } }
        self.now = now
        self.monotonicNow = monotonicNow
        self.slowProviderRefreshThreshold = slowProviderRefreshThreshold
        self.providerRefreshTimeout = providerRefreshTimeout
        self.notificationSettings = notificationSettings
        self.postNotification = postNotification
            ?? { idPrefix, title, subtitle, body in
                await AppNotifications.shared.post(idPrefix: idPrefix, title: title, subtitle: subtitle, body: body)
            }
        self.providerIdentityKeys = providerIdentityKeys
        self.currentIdentityKey = currentIdentityKey
        self.resetNotices = resetNotices
        self.meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: Self.defaultMeterStyle)
        self.resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: Self.defaultResetDisplayMode)
        self.alwaysShowPacing = defaults.bool(forKey: Self.alwaysShowPacingKey, default: Self.defaultAlwaysShowPacing)
        // Stale-while-revalidate: load whatever was cached (expired included) so the menu bar and
        // dashboard show last-known values immediately at launch instead of "—"; the refresh loop
        // replaces them as soon as fresh data lands.
        //
        // Account swap guard: when a claude/codex card's CURRENT account identity is known, a cached
        // entry only paints if the account that produced it matches. After a swap at the same home the
        // card id still matches, so without this check the previous account's limits and plan would
        // paint under the new account until the first successful refresh. A card whose current
        // identity is unresolved (logged out, keyring-mode Codex) can't be verified either way — it
        // keeps its cache, exactly as before the guard existed. Non-account providers are unaffected.
        let loaded = cache.loadSnapshots(providerIDs: registry.providers.map(\.id))
            .filter { cardID, _ in
                guard cache.hasStaleAccountStamp(providerID: cardID, currentIdentityKey: providerIdentityKeys[cardID]) else {
                    return true
                }
                AppLog.info(.cache, "stale account cache discarded for \(cardID)")
                return false
            }
        self.localSnapshots = loaded
        self.snapshots = loaded
        // Only a snapshot the card's current account provably produced may seed a provider's fallback.
        for (cardID, snapshot) in loaded {
            let owner = cache.producedByIdentityKey(providerID: cardID)
            localSnapshotOwners[cardID] = owner
            localSnapshotRevisions[cardID] = cache.storedRevision(for: cardID)
            guard let identity = providerIdentityKeys[cardID], owner == identity else { continue }
            providersByID[cardID]?.adoptLaunchSnapshot(snapshot)
        }
    }

    func updateLocalSnapshot(_ snapshot: ProviderSnapshot?, for providerID: String, owner: String?) {
        localSnapshotOwners[providerID] = owner
        localSnapshotRevisions[providerID] = snapshot == nil ? nil : cache.storedRevision(for: providerID)
        localSnapshots[providerID] = snapshot
    }
}
