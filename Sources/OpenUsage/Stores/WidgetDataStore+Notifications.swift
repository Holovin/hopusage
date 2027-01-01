import Foundation

extension WidgetDataStore {
    /// Evaluate every visible, enabled metric for a quota pace milestone and post a notification for any
    /// that just crossed one. Driven from the periodic loop *after* `refreshAll`, so it catches pace
    /// worsening from time passing (not only from a fresh fetch). Deduped per metric per reset window by
    /// the evaluator's per-key state. No-data metrics never fire; bounded level-only metrics can fire
    /// Almost Out, but not pace-based milestones. A no-op when notifications are unconfigured
    /// (tests/previews) or all triggers are off.
    ///
    /// State for metrics not visited this pass (e.g. a provider the user just disabled, or a metric
    /// removed from the layout) is pruned, so re-enabling/re-adding starts fresh rather than carrying a
    /// stale "already fired" flag.
    func evaluateNotifications(now: Date = Date()) async {
        guard let settingsProvider = notificationSettings else { return }
        let toggles = settingsProvider().toggles
        // Gather this pass's enabled, bounded, visible metrics — unbounded rows and charts have no pace
        // story (their meterState never fires), so they're skipped here rather than occupying state.
        // Order is the layout order; the evaluator prunes state for anything not passed this pass.
        // Deliberate delta from the pre-extraction loop: the pass decides from this snapshot, taken
        // before the first delivery `await`, where the old inline loop re-read `data(for:)` between
        // deliveries — a mid-pass refresh no longer changes later metrics' inputs within one pass.
        // Fork: a row's companions (Fable under Weekly) are alerted on as metrics of their own.
        let metrics = orderedDescriptors()
            .filter { isProviderEnabled($0.providerID) }
            .flatMap { [$0] + $0.companions }
            .compactMap { descriptor -> QuotaNotificationEvaluator.Metric? in
                let data = primaryData(for: descriptor)
                guard data.isBounded else { return nil }
                let providerID = descriptor.providerID
                return QuotaNotificationEvaluator.Metric(
                    key: "\(providerID).\(descriptor.id)",
                    providerID: providerID,
                    data: data,
                    account: localSnapshotOwners[providerID]
                )
            }
        await notificationEvaluator.evaluate(
            metrics: metrics,
            toggles: toggles,
            now: now,
            providerName: { [providersByID] id in providersByID[id]?.provider.displayName ?? id },
            post: postNotification
        )
    }

    /// Fork: feeds a reading to the early-reset notices with the limits turned on for the card, a row's
    /// companions (Fable under Weekly) included. Cards without a resolved owner use the account the
    /// provider recorded itself, when it did.
    func observeResets(
        _ snapshot: ProviderSnapshot, providerID: String, account: String?, deferPersistence: Bool = false
    ) {
        guard let resetNotices else { return }
        let shown = shownDescriptors(providerID)
            .flatMap { [$0] + $0.companions }
            .map(\.metricLabel)
        resetNotices.observe(
            snapshot, providerID: providerID,
            account: account ?? snapshot.producedByAccount, shownLimits: Set(shown),
            deferPersistence: deferPersistence || refreshState.snapshotRebuildDeferrals > 0
        )
    }
}
