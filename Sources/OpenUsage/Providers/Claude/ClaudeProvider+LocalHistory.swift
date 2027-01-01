import Foundation

extension ClaudeProvider {
    func snapshotWithLocalUsage(
        mapped initialUsage: ClaudeMappedUsage,
        warning: String?
    ) async -> ProviderSnapshot {
        var mapped = initialUsage
        // Local spend tiles, scanned natively from Claude Code's session logs and priced through the
        // shared pricing store, merged with Claude usage that happened inside pi (attributed back here).
        // Both scans run on their scanner actors, off the main actor, and do not require an OAuth login.
        let pricing = await pricing()
        let scanDate = now()
        async let native = logUsageScanner.scopedScan(now: scanDate, pricing: pricing)
        async let pi = allowsUnattributedPiUsage
            ? piUsageScanner.scan(cardID: provider.id, now: scanDate, pricing: pricing)
            : nil
        let (nativeScan, piScan) = await (native, pi)
        let api = await apiUsage.current()
        // A pinned card can keep its own credentials while the terminal login changes during
        // the scan or billing request. Recheck attribution before constructing any spend lines.
        let context = nativeScan.context == nil ? nil : await logUsageScanner.terminalOwnership().context
        let changed = context != nativeScan.context
        if changed {
            AppLog.warn(LogTag.plugin("claude"), "terminal session ownership changed during refresh")
        }
        var usageHistory: ProviderUsageHistory?
        // Cancellation can land between the native and pi scans. Treat the pair as one unit so a
        // partial result cannot replace the last-good combined history in WidgetDataStore.
        if !changed, !Task.isCancelled, let scan = DailyUsageAccumulator.merged([nativeScan.history, piScan]) {
            let note = piScan == nil
                ? "From your Claude usage history (estimated)"
                : "From your Claude usage history and pi (estimated)"
            usageHistory = scan
            SpendTileMapper.appendHistory(scan, to: &mapped.lines, now: now(), note: note)
        }

        MetricLine.appendNoDataIfNeeded(&mapped.lines)
        if let line = api.line { mapped.lines.append(line) }
        let historyWarning = changed ? "Local token history is still updating." : nil
        let warnings = [warning, api.warning, historyWarning].compactMap { $0 }
        var snapshot = ProviderSnapshot.make(
            provider: provider,
            plan: mapped.plan,
            lines: mapped.lines,
            refreshedAt: now(),
            usageHistory: usageHistory,
            warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")
        )
        snapshot.historyContext = context
        let titles = ClaudeUsageMapper.lineTitles(plan: mapped.plan)
        snapshot.lineTitles = titles.isEmpty ? nil : titles
        let resetNames = resetGrantsCheck?.status?.resetNames(now: now()) ?? []
        snapshot.resetNames = resetNames.isEmpty ? nil : resetNames
        return snapshot
    }
}
