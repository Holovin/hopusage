import Darwin
import Foundation
import os

struct ProviderSnapshotCache {
    private struct Payload: Codable {
        var snapshots: [String: ProviderSnapshot]
        /// Card id → the account identity key that produced the stored snapshot. A sidecar map rather
        /// than a field on `ProviderSnapshot` because that model is serialized verbatim to the local
        /// HTTP API (`LocalUsageAPI`) — the stamp is cache bookkeeping, not wire data. Absent for
        /// providers without an account identity (everything outside the claude/codex families).
        var producedByIdentityKeys: [String: String]
    }

    /// In-memory mirror of the persisted blob. Reads (`snapshot`, `loadSnapshots`, and the read inside
    /// `store`) hit this instead of re-decoding the whole all-providers JSON from `UserDefaults` on
    /// every call — a refresh pass otherwise paid O(N) full decodes (plus O(N) encodes) per pass on the
    /// MainActor. The blob is decoded at most once per cache instance (first access); writes update the
    /// mirror and persist through. Lock-backed so the value-type cache memoizes across calls and stays
    /// safe to share.
    private let memo = OSAllocatedUnfairLock<Payload?>(initialState: nil)

    /// Provider IDs whose snapshot was written by `store` *during this cache instance's lifetime* (i.e.
    /// this running session). The freshness gate (`snapshot(providerID:)`) trusts a snapshot only when
    /// its provider is in here — so a snapshot loaded from disk on launch is shown (via `loadSnapshots`)
    /// but never counts as fresh, forcing one refresh on the first post-launch pass. Lock-backed for the
    /// same reason as `memo`: the value-type cache shares it across copies and stays safe. See #697.
    private let sessionWrites = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    /// Providers stored with `persist: false` that `persistPending` still has to merge to disk.
    private let deferredProviderIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    /// Orders writers across processes (the menu-bar app and the `hopusage` CLI share this cache). Every
    /// write re-reads the stored blob under this lock and merges its own entry into it, so neither
    /// process can drop entries the other stored since it last read. `nil` (tests, previews) still
    /// merges, serialized only within this process.
    private let lockURL: URL?
    private static let processLock = NSLock()

    /// The lock file the app and the CLI share. Holds no data.
    static var sharedLockURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HopUsage/.provider-snapshots.lock")
    }

    private let userDefaults: UserDefaults
    private let storageKey: String
    /// A snapshot written this session stays fresh for exactly one refresh interval, then expires so the
    /// periodic loop refetches on schedule. A snapshot loaded from a *previous* session (off disk) is never
    /// fresh regardless of its `refreshedAt` — see `sessionWrites`. Tests inject a fixed TTL for a
    /// deterministic freshness window.
    private let ttl: TimeInterval
    /// The menu-bar app deliberately refreshes once per launch, even when its persisted snapshot is
    /// young. A one-shot reader has no meaningful session, so it opts into timestamp-only freshness.
    private let allowsPersistedFreshness: Bool
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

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
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.ttl = ttl
        self.allowsPersistedFreshness = allowsPersistedFreshness
        self.lockURL = lockURL
        self.now = now
        // Milliseconds, not whole seconds: the app and the CLI can both write within one second, and
        // `mergeIntoStore` orders their entries by `refreshedAt`. A v9 payload written with whole
        // seconds still decodes.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Self.fractionalDateStyle))
        }
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: Self.fractionalDateStyle) { return date }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
        }
        self.decoder = decoder
    }

    /// Every stored snapshot for the given providers, including expired ones. Display uses this
    /// (stale-while-revalidate: last-known values keep showing while a refresh runs); refresh gating
    /// still goes through the TTL-checked `snapshot(providerID:)`.
    func loadSnapshots(providerIDs: [String]) -> [String: ProviderSnapshot] {
        let providerIDSet = Set(providerIDs)
        let loaded = loadPayload().snapshots.filter { providerID, _ in
            providerIDSet.contains(providerID)
        }
        AppLog.debug(.cache, "loaded \(loaded.count) snapshots from disk")
        return loaded
    }

    func snapshot(providerID: String) -> ProviderSnapshot? {
        let snapshot = loadPayload().snapshots[providerID]
        guard let snapshot else { return nil }
        // Freshness has two requirements, and disk age alone is not enough: the snapshot must have been
        // written *this session* AND still be within TTL. A snapshot served from a previous session's
        // persisted blob is shown for instant paint but never gates a refresh, so every launch refetches
        // promptly instead of waiting out the previous session's remaining interval (#697).
        let writtenThisSession = sessionWrites.withLock { $0.contains(providerID) }
        let age = now().timeIntervalSince(snapshot.refreshedAt)
        let trusted = allowsPersistedFreshness || writtenThisSession
        let fresh = trusted && age < ttl
        let reason = !trusted ? "stale (not written this session)"
            : fresh ? "fresh" : "stale"
        AppLog.debug(.cache, "\(providerID) staleness \(Int(age))s vs ttl \(Int(ttl))s -> \(reason)")
        return fresh ? snapshot : nil
    }

    /// `producedByIdentityKey` is the account identity that produced this snapshot (the card's identity
    /// at write time); `nil` for providers without account identity, or when the identity is unresolved.
    ///
    /// Returns the entry the cache now holds for this provider: the given snapshot, or a newer one
    /// another process stored meanwhile (its stamp is then `producedByIdentityKey(providerID:)`).
    /// `nil` for an error snapshot, which is never stored.
    @discardableResult
    func store(_ snapshot: ProviderSnapshot, producedByIdentityKey: String? = nil, persist: Bool = true) -> ProviderSnapshot? {
        guard !snapshot.lines.contains(where: \.isError) else {
            AppLog.debug(.cache, "skip write \(snapshot.providerID) (error snapshot)")
            return nil
        }
        AppLog.debug(.cache, "write \(snapshot.providerID)")
        // Mark this provider as written *this session* so its snapshot now satisfies the freshness gate
        // (a launch-loaded snapshot never does — see `sessionWrites`).
        sessionWrites.withLock { $0.insert(snapshot.providerID) }
        guard persist else {
            // Batched pass: update this process's view now, merge to disk in `persistPending`.
            var payload = loadPayload()
            Self.apply(snapshot, stamp: producedByIdentityKey, to: &payload)
            let updated = payload
            memo.withLock { $0 = updated }
            deferredProviderIDs.withLock { $0.insert(snapshot.providerID) }
            return snapshot
        }
        let keptNewer = mergeIntoStore([(snapshot, producedByIdentityKey)])
        return keptNewer.contains(snapshot.providerID) ? loadPayload().snapshots[snapshot.providerID] : snapshot
    }

    /// Merges the batched writes to disk. Returns the providers whose newer stored entry won over this
    /// process's write, so the caller can show that entry instead.
    @discardableResult
    func persistPending() -> Set<String> {
        let providerIDs = deferredProviderIDs.withLock { pending in
            defer { pending = [] }
            return pending
        }
        guard !providerIDs.isEmpty else { return [] }
        let payload = loadPayload()
        return mergeIntoStore(providerIDs.sorted().compactMap { providerID in
            payload.snapshots[providerID].map { ($0, payload.producedByIdentityKeys[providerID]) }
        })
    }

    /// Re-read the stored blob under the cross-process lock, lay these entries over it, write it back,
    /// and adopt the merged result as this process's view. An entry older than the one already stored
    /// for the same provider loses: a slow refresh finishing late never replaces a newer reading.
    @discardableResult
    private func mergeIntoStore(_ entries: [(ProviderSnapshot, String?)]) -> Set<String> {
        var keptNewer = Set<String>()
        withWriteLock {
            userDefaults.synchronize()
            var payload = decodeStoredPayload()
            for (snapshot, stamp) in entries {
                if let stored = payload.snapshots[snapshot.providerID], stored.refreshedAt > snapshot.refreshedAt {
                    AppLog.debug(.cache, "keep newer stored \(snapshot.providerID) over a late write")
                    keptNewer.insert(snapshot.providerID)
                    continue
                }
                Self.apply(snapshot, stamp: stamp, to: &payload)
            }
            save(payload)
            userDefaults.synchronize()
        }
        return keptNewer
    }

    private static func apply(_ snapshot: ProviderSnapshot, stamp: String?, to payload: inout Payload) {
        payload.snapshots[snapshot.providerID] = snapshot
        // Stamp (or clear) the producing account alongside the entry. A nil identity must *clear* any
        // prior stamp rather than keep it: the new snapshot is unattributable, and leaving the old
        // account's stamp would falsely bless it at the next launch's identity check.
        payload.producedByIdentityKeys[snapshot.providerID] = stamp
    }

    private func withWriteLock(_ body: () -> Void) {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        guard let lockURL else { return body() }
        do {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            AppLog.warn(.cache, "snapshot cache lock directory unavailable: \(error.localizedDescription)")
        }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            // Fail loudly but still write: an unlocked merge is better than no cache at all.
            AppLog.warn(.cache, "snapshot cache lock could not be opened (errno \(errno)); writing without it")
            return body()
        }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            AppLog.warn(.cache, "snapshot cache lock could not be taken (errno \(errno)); writing without it")
            return body()
        }
        defer { flock(fd, LOCK_UN) }
        body()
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
        if let mirror = memo.withLock({ $0 }) { return mirror }
        // First access only: decode the persisted blob once, then mirror it. (Decoding outside the
        // lock keeps `self` out of the `@Sendable` closure; cache access is MainActor-serialized in
        // production, so the worst a race could do is decode twice into the same value — harmless.)
        let loaded = decodeStoredPayload()
        memo.withLock { $0 = loaded }
        return loaded
    }

    private func decodeStoredPayload() -> Payload {
        // No stored data is the legitimate first-launch / cleared-cache case — recover to empty
        // silently. Data present but undecodable is a real problem (post-upgrade schema drift, a
        // half-written blob, a manual `defaults` edit): fail loudly, then recover to empty. A silent
        // drop here empties ALL providers' caches at once and feeds the refresh storm. Mirrors the
        // loud `save` path above. Runs at most once per cache instance (then memoized).
        guard let data = userDefaults.data(forKey: storageKey) else {
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
        do {
            return try decoder.decode(Payload.self, from: data)
        } catch {
            AppLog.warn(.cache, "cache decode failed, dropping stored snapshots: \(error.localizedDescription)")
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
    }

    private static let fractionalDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private func save(_ payload: Payload) {
        // Update the in-memory mirror first so subsequent reads see this write even if the encode
        // below fails (the running session stays correct; only persistence is best-effort).
        memo.withLock { $0 = payload }
        // Fail loudly: a swallowed encode error would silently drop a snapshot from the persisted
        // cache. No behavior change (the write is still best-effort), but the failure is now visible.
        do {
            let data = try encoder.encode(payload)
            userDefaults.set(data, forKey: storageKey)
        } catch {
            AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)")
        }
    }
}
