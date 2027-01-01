import Foundation

extension WidgetDataStore {
    @MainActor
    final class RefreshState {
        /// Bumped whenever a setting the provider reads at fetch time changes; a refresh that started under
        /// an older generation fetched for the old value and is not published.
        var settingsGenerations: [String: Int] = [:]
        /// At most one queued post-change refresh per provider; later changes join it.
        var settingsRefreshTasks: [String: Task<Void, Never>] = [:]
        var inFlightWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        /// Per-provider earliest next-probe time after a failure (see `failureRetryBackoff`). Not part of
        /// observable UI state, so it's excluded from `@Observable` tracking.
        struct Failure {
            let retryAfter: Date
            let owner: String?
        }
        var failures: [String: Failure] = [:]
        var snapshotRebuildDeferrals = 0
        var pendingSnapshotRebuild = false
        var pendingResets: [String: (generation: Int?, owner: String?)] = [:]
        var coalescedRebuildTask: Task<Void, Never>?
    }

    /// Refresh every enabled provider, concurrently — one slow provider never delays the rest.
    /// Everything stays MainActor-isolated; the overlap happens at the network awaits inside each
    /// provider, and the per-provider in-flight guard in `refresh` still prevents duplicate fetches.
    /// `force` bypasses the snapshot cache (the manual "refresh now" path); the periodic loop keeps
    /// honoring it.
    func refreshAll(force: Bool = false) async {
        // `Task {}` from MainActor context inherits the isolation (a task-group child can't capture
        // the non-Sendable store), so: fire one task per provider, then await them all.
        let providerIDs = registry.providers.map(\.id).filter { isProviderEnabled($0) }
        let start = monotonicNow()
        AppLog.info(.refresh, "batch start (\(providerIDs.count) providers, force=\(force))")
        refreshState.snapshotRebuildDeferrals += 1
        let batch = ProviderRefreshBatch()
        let tasks = providerIDs.map { providerID in
            Task {
                await ProviderRefreshContext.$batch.withValue(batch) {
                    await self.refresh(providerID: providerID, force: force, notifyHistoryChange: false)
                }
            }
        }
        var outcomes: [RefreshOutcome] = []
        outcomes.reserveCapacity(tasks.count)
        for task in tasks {
            outcomes.append(await task.value)
        }
        refreshState.snapshotRebuildDeferrals -= 1
        if refreshState.snapshotRebuildDeferrals == 0 {
            refreshState.coalescedRebuildTask?.cancel()
            refreshState.coalescedRebuildTask = nil
            await persistSnapshotUpdates()
        }
        // Stamp the end of the pass. The footer counts down to the loop's own `nextScheduledRefreshAt`;
        // this is only its fallback before the loop first sleeps.
        lastRefreshAt = Date()
        let durationMs = durationMilliseconds(since: start)
        // Count THIS batch's actual outcomes, not the long-lived `providerErrors` map (which persists
        // across passes, so reading it would miscount cache hits and stale earlier failures).
        let refreshed = outcomes.count { $0 == .refreshed }
        let failed = outcomes.count { $0 == .failed }
        let cached = outcomes.count { $0 == .cacheHit }
        let backedOff = outcomes.count { $0 == .backedOff }
        if refreshed > 0 { onLocalHistoryChanged?() }
        AppLog.info(.refresh, "batch end (\(durationMs)ms, \(refreshed) ok / \(failed) failed / \(cached) cached / \(backedOff) backed off)")
    }

    /// The user's own Refresh. It's the only refresh that lets a login they denied ask again.
    func refreshOnUserRequest(providerID: String? = nil) async {
        KeychainAccessGuard.forgetDenials()
        if let providerID {
            await refresh(providerID: providerID, force: true)
        } else {
            await refreshAll(force: true)
        }
    }

    /// What a single provider's refresh actually did this pass, so `refreshAll` can summarize the batch
    /// from real outcomes rather than cumulative error state. `.backedOff` is a probe deliberately skipped
    /// because the provider failed within the last `failureRetryBackoff` — distinct from `.skipped`
    /// (disabled / unknown / already in flight) so a wake-burst's suppression is visible in the logs.
    enum RefreshOutcome: Sendable { case refreshed, failed, cacheHit, skipped, backedOff }

    @discardableResult
    func refresh(
        providerID: String,
        force: Bool = false,
        notifyHistoryChange: Bool = true
    ) async -> RefreshOutcome {
        guard isProviderEnabled(providerID) else { return .skipped }
        // Skip if an in-flight refresh already owns this provider (e.g. the background timer racing the
        // first popover open), so we never fire duplicate network calls for the same provider. Claimed
        // before the first suspension point (resolving the owner) so two callers can't both pass.
        guard !refreshingProviderIDs.contains(providerID) else {
            AppLog.debug(.refresh, "cache skip \(providerID) (already in flight)")
            return .skipped
        }
        refreshingProviderIDs.insert(providerID)
        defer { endInFlightRefresh(providerID) }
        let settingsGeneration = refreshState.settingsGenerations[providerID]
        let revision = cache.settingsRevision(for: providerID)
        discardOutdatedReading(providerID, currentRevision: revision)
        func settingsAreCurrent() -> Bool {
            let current = cache.settingsRevision(for: providerID)
            guard current == revision, refreshState.settingsGenerations[providerID] == settingsGeneration else {
                discardOutdatedReading(providerID, currentRevision: current)
                return false
            }
            return true
        }
        // The account signed in right now, not the one resolved at launch: a switch at the same home
        // while the app runs must neither cache-hit nor stamp under the previous account.
        let deadline = ContinuousClock.now.advanced(by: .seconds(providerRefreshTimeout))
        func timedOut(owner: String?) -> RefreshOutcome {
            guard !Task.isCancelled, settingsAreCurrent()
            else { return .skipped }
            providerErrors[providerID] = "Refresh timed out after \(Int(providerRefreshTimeout))s"
            refreshState.failures[providerID] = .init(
                retryAfter: now().addingTimeInterval(Self.failureRetryBackoff), owner: owner
            )
            AppLog.warn(.refresh, "\(providerID) timed out after \(Int(providerRefreshTimeout))s")
            onRefreshOutcome?(providerID, .failed, .network, force)
            return .failed
        }

        guard let before = await resolveOwner(providerID, until: deadline) else {
            return timedOut(owner: localSnapshotOwners[providerID])
        }
        let ownerBefore = before.key
        guard !Task.isCancelled, settingsAreCurrent() else { return .skipped }
        reconcileOwner(providerID, owner: ownerBefore)
        // A TTL-fresh entry that provably belongs to another account (swap since it was written) must
        // not short-circuit the refresh — under persisted freshness (the one-shot CLI) it would copy
        // the previous account's snapshot back in. Treat it as a miss so the fetch overwrites it.
        let staleAccountStamp = cache.hasStaleAccountStamp(
            providerID: providerID,
            currentIdentityKey: ownerBefore
        )
        if !force, !staleAccountStamp, let cached = cache.snapshot(providerID: providerID) {
            // Skip the no-op write: `@Observable` doesn't compare values, so unconditionally
            // re-assigning an unchanged snapshot would re-render the menu-bar label every pass.
            AppLog.debug(.refresh, "cache hit \(providerID)")
            let stamp = cache.producedByIdentityKey(providerID: providerID)
            if localSnapshots[providerID] != cached || localSnapshotOwners[providerID] != stamp {
                updateLocalSnapshot(cached, for: providerID, owner: stamp)
                requestSnapshotRebuild()
                observeResets(cached, providerID: providerID, account: ownerBefore)
            }
            return .cacheHit
        }
        if !force { AppLog.debug(.refresh, "cache miss \(providerID)") }

        // A provider that just failed isn't cached, so nothing else stops the loop from re-probing it on
        // every wake. Hold off until its backoff expires; the manual `force` refresh ignores the backoff.
        if !force, let failure = refreshState.failures[providerID], now() < failure.retryAfter {
            AppLog.debug(.refresh, "backoff skip \(providerID) (failed <\(Int(Self.failureRetryBackoff))s ago)")
            return .backedOff
        }

        guard let provider = providersByID[providerID] else { return .skipped }
        let start = monotonicNow()
        // A provider that never returns would otherwise hold the in-flight entry — and the spinner —
        // forever. Past the deadline, stop waiting and treat it as any other failed refresh.
        // Leave time for one last identity read even on a network timeout.
        let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
        let reserve = currentIdentityKey != nil && ownerBefore != nil ? min(remaining / 10, .seconds(1)) : .zero
        let fetched = await ProviderRefreshDeadline.snapshot(
            from: provider, force: force, until: deadline - reserve
        )
        // A key or period changed mid-fetch: this answer (or failure) belongs to the old value. The
        // queued post-change refresh publishes the current one.
        guard settingsAreCurrent() else {
            AppLog.info(.refresh, "\(providerID) settings changed during refresh; result dropped")
            return .skipped
        }
        // A failure or timeout belongs to the login that started the request, just like a success.
        guard !Task.isCancelled else { return .skipped }
        guard let after = await resolveOwner(providerID, until: deadline) else {
            return timedOut(owner: ownerBefore)
        }
        let ownerAfter = after.key
        guard !Task.isCancelled, settingsAreCurrent() else { return .skipped }
        reconcileOwner(providerID, owner: ownerAfter)
        guard ownerAfter == ownerBefore else {
            AppLog.info(.refresh, "\(providerID) account changed during refresh; result dropped")
            return .skipped
        }
        guard var snapshot = fetched else { return timedOut(owner: ownerBefore) }
        let durationMs = durationMilliseconds(since: start)
        if TimeInterval(durationMs) >= slowProviderRefreshThreshold * 1000 {
            AppLog.warn(
                .refresh,
                "\(providerID) slow refresh (\(durationMs)ms, threshold=\(Int(slowProviderRefreshThreshold * 1000))ms)"
            )
        }
        if let message = Self.errorMessage(in: snapshot) {
            providerErrors[providerID] = message
            // Negative-cache the failure so a wake burst can't re-probe this provider in a tight loop.
            refreshState.failures[providerID] = .init(
                retryAfter: now().addingTimeInterval(Self.failureRetryBackoff), owner: ownerBefore
            )
            AppLog.warn(.refresh, "\(providerID) failed: \(message)")
            onRefreshOutcome?(providerID, .failed, snapshot.errorCategory, force)
            return .failed
        }
        if providerErrors[providerID] != nil {
            providerErrors[providerID] = nil
        }
        // Recovered: drop any backoff so the provider resumes the normal cadence immediately.
        refreshState.failures[providerID] = nil
        // A provider can refresh its live limits successfully while its optional local log/CSV scan
        // produces no result. Keep only the last-good normalized history in that case; the new plan,
        // limits, warnings, and timestamp still win. A non-nil empty history remains authoritative and
        // clears the old rows, because it proves the scan completed and found no usage.
        // The history is carried only when the same account produced it: the stamp of the stored
        // snapshot (claude/codex cards) and the token subject a provider records itself (Cursor).
        // A partial read keeps the complete history for one refresh only. A log that stays unreadable
        // must not freeze the totals, so the next partial read is published with its warning.
        let isPartialRead = snapshot.usageHistory?.hasReadFailures == true
        if snapshot.usageHistory == nil || isPartialRead,
           localSnapshotOwners[providerID] == ownerAfter,
           let previous = localSnapshots[providerID], snapshot.canCarryHistory(from: previous),
           let history = previous.usageHistory,
           !isPartialRead || (history.hasReadFailures != true && previous.keptHistoryAfterPartialRead != true),
           let descriptor = registry.historyDescriptorsByProvider[providerID]
        {
            snapshot.historyContext = previous.historyContext
            snapshot.usageHistory = history
            snapshot = UsageHistorySnapshotRenderer.render(
                local: snapshot,
                history: history,
                descriptor: descriptor,
                now: now(),
                combined: false
            )
            snapshot.keptHistoryAfterPartialRead = isPartialRead ? true : previous.keptHistoryAfterPartialRead
            AppLog.debug(.refresh, "preserved last-good history for \(providerID) after scan miss")
        }
        // Stamp the write with the account that was current for the whole fetch; nil (no stamp) for
        // non-account providers and for cards whose identity is unresolved.
        cache.store(snapshot, producedByIdentityKey: ownerAfter, persist: false,
                    settingsGeneration: settingsGeneration, settingsRevision: revision)
        updateLocalSnapshot(snapshot, for: providerID, owner: ownerAfter)
        if resetNotices != nil {
            refreshState.pendingResets[providerID] = (settingsGeneration, ownerAfter)
        }
        requestSnapshotRebuild()
        if refreshState.snapshotRebuildDeferrals == 0 {
            await persistSnapshotUpdates()
            guard settingsAreCurrent() else { return .skipped }
        }
        if notifyHistoryChange { onLocalHistoryChanged?() }
        AppLog.info(.refresh, "\(providerID) ok (\(durationMs)ms)")
        onRefreshOutcome?(providerID, .refreshed, nil, force)
        return .refreshed
    }

    /// A card whose current owner is known must not keep painting a snapshot another account
    /// produced (the account changed at the default home since that snapshot was stored).
    private func reconcileOwner(_ providerID: String, owner: String?) {
        guard let owner else { return }
        if let failure = refreshState.failures[providerID], failure.owner != owner {
            clearFailureBackoff(for: providerID)
            providerErrors[providerID] = nil
        }
        guard localSnapshots[providerID] != nil, localSnapshotOwners[providerID] != owner
        else { return }
        AppLog.info(.refresh, "\(providerID) last-good snapshot belongs to another account; hidden")
        updateLocalSnapshot(nil, for: providerID, owner: nil)
        requestSnapshotRebuild()
    }

    /// A valid observation may have no account. A missing observation means the deadline won.
    private struct OwnerObservation: Sendable { let key: String? }

    private func resolveOwner(_ providerID: String, until end: ContinuousClock.Instant) async -> OwnerObservation? {
        guard let currentIdentityKey else { return OwnerObservation(key: providerIdentityKeys[providerID]) }
        return await ProviderRefreshDeadline.value(until: end) {
            OwnerObservation(key: await currentIdentityKey(providerID))
        }
    }

    /// Rejecting an in-flight answer is insufficient if a previous period was already on screen.
    private func discardOutdatedReading(_ id: String, currentRevision: String) {
        guard let displayed = localSnapshotRevisions[id], displayed != currentRevision else { return }
        updateLocalSnapshot(nil, for: id, owner: nil)
        refreshState.pendingResets[id] = nil
        clearFailureBackoff(for: id)
        providerErrors[id] = nil
        requestSnapshotRebuild()
    }

    private func durationMilliseconds(since start: TimeInterval) -> Int {
        max(0, Int((monotonicNow() - start) * 1000))
    }

    /// A setting the provider reads at fetch time (API key, billing-period start) just changed: fetch
    /// again for the new value right away.
    ///
    /// A refresh already in flight was fetched for the old value: it is invalidated (not published),
    /// and one forced refresh runs after it ends, reading whatever is current then. Rapid changes
    /// (stepping through a picker) join that one queued refresh instead of each queueing their own.
    ///
    /// Fork: `keepingInFlight` is for one more pass while the setting itself is unchanged; the refresh in
    /// flight still publishes.
    @discardableResult
    func refreshAfterSettingsChange(providerID: String, keepingInFlight: Bool = false) -> Task<Void, Never> {
        if !keepingInFlight {
            refreshState.settingsGenerations[providerID, default: 0] += 1
            cache.invalidateFreshness(providerID: providerID)
            discardOutdatedReading(providerID, currentRevision: cache.settingsRevision(for: providerID))
        }
        clearFailureBackoff(for: providerID)
        if let queued = refreshState.settingsRefreshTasks[providerID] { return queued }
        let task = Task { [weak self] in
            guard let self else { return }
            while self.refreshingProviderIDs.contains(providerID) {
                await withCheckedContinuation { self.refreshState.inFlightWaiters[providerID, default: []].append($0) }
            }
            // Leave the queue before starting, so a change made during this refresh queues another.
            self.refreshState.settingsRefreshTasks[providerID] = nil
            await self.refresh(providerID: providerID, force: true)
        }
        refreshState.settingsRefreshTasks[providerID] = task
        return task
    }

    private func endInFlightRefresh(_ providerID: String) {
        refreshingProviderIDs.remove(providerID)
        for waiter in refreshState.inFlightWaiters.removeValue(forKey: providerID) ?? [] { waiter.resume() }
    }

    /// Re-enabling a provider should immediately retry a failure from before it was disabled.
    func clearFailureBackoff(for providerID: String) {
        refreshState.failures[providerID] = nil
    }

    private func requestSnapshotRebuild() {
        guard refreshState.snapshotRebuildDeferrals > 0 else {
            rebuildRenderedSnapshots()
            return
        }
        refreshState.pendingSnapshotRebuild = true
        guard refreshState.coalescedRebuildTask == nil else { return }
        refreshState.coalescedRebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.refreshState.coalescedRebuildTask = nil
            await self.persistSnapshotUpdates()
        }
    }

    /// Synchronous only at termination, when returning to the main run loop is no longer guaranteed.
    func flushPendingSnapshotWork() {
        publishPendingBatch()
        finishSnapshotUpdates(cache.persistPending())
    }

    func persistSnapshotUpdates() async {
        publishPendingBatch()
        let replacements = await cache.persistPendingInBackground()
        finishSnapshotUpdates(replacements)
    }

    private func publishPendingBatch() {
        if refreshState.pendingSnapshotRebuild {
            refreshState.pendingSnapshotRebuild = false
            rebuildRenderedSnapshots()
        }
    }

    private func finishSnapshotUpdates(_ replacements: [ProviderSnapshotCache.Entry]) {
        adoptNewerSnapshots(replacements)
        // Another flush can finish first. Leave any still-unconfirmed reading for its own completion.
        for (id, pending) in refreshState.pendingResets where !cache.hasPendingWrite(for: id) {
            refreshState.pendingResets[id] = nil
            guard refreshState.settingsGenerations[id] == pending.generation,
                  localSnapshotOwners[id] == pending.owner, let snapshot = localSnapshots[id],
                  cache.matches(snapshot, owner: pending.owner)
            else { continue }
            observeResets(snapshot, providerID: id, account: pending.owner, deferPersistence: true)
        }
        resetNotices?.persistPending()
    }

    private func adoptNewerSnapshots(_ replacements: [ProviderSnapshotCache.Entry]) {
        guard !replacements.isEmpty else { return }
        let stored = cache.loadSnapshots(providerIDs: replacements.map { $0.snapshot.providerID })
        var adopted = false
        for entry in replacements {
            let id = entry.snapshot.providerID
            guard refreshState.settingsGenerations[id] == entry.settingsGeneration,
                  localSnapshots[id] == entry.snapshot, localSnapshotOwners[id] == entry.owner
            else { continue }
            guard cache.settingsRevision(for: id) == entry.settingsRevision else {
                updateLocalSnapshot(nil, for: id, owner: nil)
                adopted = true
                continue
            }
            guard let newer = stored[id], cache.producedByIdentityKey(providerID: id) == entry.owner,
                  entry.snapshot.canCarryHistory(from: newer)
            else { continue }
            updateLocalSnapshot(newer, for: id, owner: entry.owner)
            adopted = true
        }
        if adopted { rebuildRenderedSnapshots() }
    }

    /// A snapshot that carries only error lines is a failed refresh; its message comes from the badge.
    private static func errorMessage(in snapshot: ProviderSnapshot) -> String? {
        guard !snapshot.lines.isEmpty, snapshot.lines.allSatisfy(\.isError) else { return nil }
        if case .badge(_, let text, _, _) = snapshot.lines[0] { return text }
        return "Refresh failed"
    }
}
