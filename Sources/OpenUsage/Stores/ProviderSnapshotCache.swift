import Foundation
import os

struct ProviderSnapshotCache {
    typealias Entry = SnapshotPersistenceCoordinator.Entry
    private typealias Payload = SnapshotPersistenceCoordinator.Payload

    /// The value-type cache shares one mirror, session freshness gate and writer across copies.
    private struct State: Sendable {
        var payload: Payload?
        var sessionWrites = Set<String>()
        var nextRevision = 0
        var dirty: [String: Entry] = [:]
        var unconfirmed: [String: Int] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let writer: SnapshotPersistenceCoordinator

    /// The lock file the app and the CLI share. Holds no data.
    static var sharedLockURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HopUsage/.provider-snapshots.lock")
    }

    /// A snapshot written this session stays fresh for exactly one refresh interval, then expires so the
    /// periodic loop refetches on schedule. A snapshot loaded from a *previous* session (off disk) is never
    /// fresh regardless of its `refreshedAt` — see `sessionWrites`. Tests inject a fixed TTL for a
    /// deterministic freshness window.
    private let ttl: TimeInterval
    /// The menu-bar app deliberately refreshes once per launch, even when its persisted snapshot is
    /// young. A one-shot reader has no meaningful session, so it opts into timestamp-only freshness.
    private let allowsPersistedFreshness: Bool
    private let now: () -> Date
    init(
        userDefaults: UserDefaults = .standard,
        // v3: spend / Codex credits / rate-limit-resets rows moved from `.text` (a parsed display string)
        // to `.values` (raw numbers). Bumping the key drops pre-upgrade caches so the new `.values`-based
        // widgets never try to resolve a stale `.text` line — which would misread the fused string
        // (tokens tile showing the dollar amount, combined dropping tokens) until the first refresh.
        // v4/v5: `.values` rows gained Codex reset-credit expiry data — v4 carried a single `resetsAt`,
        // v5 replaced it with an `expiriesAt` list (one per available credit, shown in the row's
        // tooltip). Old payloads decode cleanly (the absent key → empty list), but the bump refetches
        // once so the expiries show immediately on upgrade instead of after the cached snapshot expires.
        // v6: `.values` rows gained `unknownModels` (Cursor spend tiles list the unpriced models behind a
        // warning triangle). Same story — old payloads decode with an empty list, the bump just refetches
        // once so the warning shows immediately instead of after the cached snapshot expires.
        // v7: spend `.values` rows gained `modelBreakdown` for the per-model hover panel. Old payloads
        // decode cleanly without it, but the bump fetches fresh snapshots so hover panels appear right away.
        // v8: provider snapshots gained normalized daily history for iCloud aggregation. Refetch on
        // upgrade so enabling sync can publish a complete first document immediately.
        // v9: entries gained a `producedByIdentityKeys` sidecar (which account produced each snapshot),
        // so a launch after an account swap at the same home can discard the previous account's cached
        // limits/plan instead of painting them under the new account's card. Refetch on upgrade so every
        // retained entry carries a stamp from its first write.
        storageKey: String = "openusage.providerSnapshots.v9",
        ttl: TimeInterval = RefreshSetting.interval,
        allowsPersistedFreshness: Bool = false,
        lockURL: URL? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.writer = SnapshotPersistenceCoordinator(userDefaults: userDefaults, storageKey: storageKey, lockURL: lockURL)
        self.ttl = ttl
        self.allowsPersistedFreshness = allowsPersistedFreshness
        self.now = now
    }

    /// Every stored snapshot for the given providers, including expired ones. Display uses this
    /// (stale-while-revalidate: last-known values keep showing while a refresh runs); refresh gating
    /// still goes through the TTL-checked `snapshot(providerID:)`.
    func loadSnapshots(providerIDs: [String]) -> [String: ProviderSnapshot] {
        let providerIDSet = Set(providerIDs)
        let payload = loadPayload()
        let loaded = payload.snapshots.filter { providerID, _ in
            providerIDSet.contains(providerID) && payload.revision(for: providerID) == settingsRevision(for: providerID)
        }
        AppLog.debug(.cache, "loaded \(loaded.count) snapshots from disk")
        return loaded
    }

    /// An app-side settings change requires a new fetch even if a concurrent disk writer just won.
    func invalidateFreshness(providerID: String) {
        writer.invalidateSettings(for: providerID)
        state.withLock {
            $0.sessionWrites.remove(providerID)
            $0.unconfirmed[providerID] = nil
            $0.dirty[providerID] = nil
        }
    }

    func settingsRevision(for id: String) -> String {
        writer.settingsRevision(for: id)
    }

    /// The revision attached to the reading, which can differ from the current defaults.
    func storedRevision(for id: String) -> String {
        loadPayload().revision(for: id)
    }

    func snapshot(providerID: String) -> ProviderSnapshot? {
        let payload = loadPayload()
        guard let snapshot = payload.snapshots[providerID],
              payload.revision(for: providerID) == settingsRevision(for: providerID) else { return nil }
        // Freshness has two requirements, and disk age alone is not enough: the snapshot must have been
        // written *this session* AND still be within TTL. A snapshot served from a previous session's
        // persisted blob is shown for instant paint but never gates a refresh, so every launch refetches
        // promptly instead of waiting out the previous session's remaining interval (#697).
        let writtenThisSession = state.withLock { $0.sessionWrites.contains(providerID) }
        let age = now().timeIntervalSince(snapshot.refreshedAt)
        let trusted = allowsPersistedFreshness || writtenThisSession
        let fresh = trusted && age < ttl
        let reason = !trusted ? "stale (not written this session)"
            : fresh ? "fresh" : "stale"
        AppLog.debug(.cache, "\(providerID) staleness \(Int(age))s vs ttl \(Int(ttl))s -> \(reason)")
        return fresh ? snapshot : nil
    }

    /// Update the mirror immediately. The app batches writes, including for a single manual refresh,
    /// and drains them asynchronously. Synchronous callers can still seed or flush the cache directly.
    @discardableResult
    func store(
        _ snapshot: ProviderSnapshot, producedByIdentityKey: String? = nil, persist: Bool = true,
        settingsGeneration: Int? = nil, settingsRevision: String? = nil
    ) -> ProviderSnapshot? {
        guard !snapshot.lines.contains(where: \.isError) else {
            AppLog.debug(.cache, "skip write \(snapshot.providerID) (error snapshot)")
            return nil
        }
        let id = snapshot.providerID
        let revision = settingsRevision ?? self.settingsRevision(for: id)
        _ = loadPayload()
        state.withLock { state in
            state.sessionWrites.insert(id)
            state.nextRevision &+= 1
            let entry = Entry(snapshot: snapshot, owner: producedByIdentityKey,
                              revision: state.nextRevision, settingsGeneration: settingsGeneration, settingsRevision: revision)
            state.payload?.apply(entry)
            state.dirty[id] = entry
            state.unconfirmed[id] = entry.revision
        }
        if persist { persistPending() }
        return loadPayload().snapshots[id]
    }

    /// Submit before the first suspension. The exit hook can wait for a write even when its caller
    /// is suspended and the main actor is no longer servicing continuations.
    private func submitPending() -> Bool {
        state.withLock { [writer] state in
            guard !state.unconfirmed.isEmpty else { return false }
            writer.submit(Array(state.dirty.values))
            state.dirty.removeAll(keepingCapacity: true)
            return true
        }
    }

    func hasPendingWrite(for id: String) -> Bool {
        state.withLock { $0.unconfirmed[id] != nil }
    }

    func matches(_ snapshot: ProviderSnapshot, owner: String?) -> Bool {
        let payload = loadPayload()
        return payload.revision(for: snapshot.providerID) == settingsRevision(for: snapshot.providerID)
            && payload.producedByIdentityKeys[snapshot.providerID] == owner && payload.snapshots[snapshot.providerID] == snapshot
    }

    @MainActor
    func persistPendingInBackground() async -> [Entry] {
        guard submitPending() else { return [] }
        await writer.waitForWrites()
        return acceptCompletedWrites()
    }

    @discardableResult
    func persistPending() -> [Entry] {
        guard submitPending() else { return [] }
        writer.waitForWritesAtExit()
        return acceptCompletedWrites()
    }

    /// Only the latest submitted revision for each card may replace its in-memory reading.
    /// The caller checks the owner and settings generation again before showing a replacement.
    private func acceptCompletedWrites() -> [Entry] {
        let merges = writer.takeCompleted()
        return state.withLock { [writer] state in
            var superseded: [Entry] = []
            for merge in merges {
                guard let payload = merge.payload else {
                    // A late failure cannot requeue an older value over the latest reading.
                    for entry in merge.entries where state.unconfirmed[entry.snapshot.providerID] == entry.revision {
                        state.dirty[entry.snapshot.providerID] = entry
                    }
                    continue
                }
                for entry in merge.entries {
                    let id = entry.snapshot.providerID
                    guard state.unconfirmed[id] == entry.revision else { continue }
                    state.unconfirmed[id] = nil
                    guard merge.keptNewer.contains(id) else { continue }
                    superseded.append(entry)
                }
                // Include changes made by another process to other cards, but never let an earlier
                // merge replace a newer in-memory submission or lose sub-millisecond precision.
                for (id, stored) in payload.snapshots where state.unconfirmed[id] == nil {
                    let revision = payload.revision(for: id)
                    guard revision == writer.settingsRevision(for: id) else { continue }
                    if let local = state.payload?.snapshots[id], state.payload?.revision(for: id) == revision {
                        guard local.refreshedAt < stored.refreshedAt else { continue }
                        if state.payload?.producedByIdentityKeys[id] != payload.producedByIdentityKeys[id]
                            || !local.canCarryHistory(from: stored) {
                            // Never promote an incompatible CLI reading to a fresh app-session hit.
                            state.sessionWrites.remove(id)
                        }
                    }
                    state.payload?.setRevision(revision, for: id)
                    state.payload?.snapshots[id] = stored
                    state.payload?.producedByIdentityKeys[id] = payload.producedByIdentityKeys[id]
                }
            }
            return superseded
        }
    }

    /// The account identity stamped when this provider's entry was stored, or `nil` when the entry is
    /// absent or was written without one. Launch filtering compares this against the card's current
    /// identity before showing a cached snapshot for an account-aware card (see `WidgetDataStore.init`).
    func producedByIdentityKey(providerID: String) -> String? {
        loadPayload().producedByIdentityKeys[providerID]
    }

    /// Whether this provider's stored entry cannot be attributed to `currentIdentityKey`: the entry
    /// exists, the card's current identity is known, and the stamp is missing or names another
    /// account. Every read path must treat such an entry as absent — the launch paint filter
    /// (`WidgetDataStore.init`), the refresh cache-hit gate (`WidgetDataStore.refresh`), and the
    /// one-shot CLI's persisted-freshness reads (`UsageReader`) — or a swap at the same home would
    /// serve the previous account's data. `false` when the identity is unresolved (`nil`): an
    /// unverifiable entry keeps painting exactly as it did before account stamps existed.
    func hasStaleAccountStamp(providerID: String, currentIdentityKey: String?) -> Bool {
        guard let currentIdentityKey else { return false }
        let payload = loadPayload()
        guard payload.snapshots[providerID] != nil else { return false }
        return payload.producedByIdentityKeys[providerID] != currentIdentityKey
    }

    private func loadPayload() -> Payload {
        if let mirror = state.withLock({ $0.payload }) { return mirror }
        let loaded = writer.decodeStoredPayload()
        return state.withLock { state in
            if let existing = state.payload { return existing }
            state.payload = loaded
            return loaded
        }
    }
}
