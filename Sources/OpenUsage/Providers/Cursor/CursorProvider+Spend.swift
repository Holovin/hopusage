import Foundation

extension CursorProvider {
    /// Shown beside the spend rows while a day in the window has no fully read version yet.
    static let incompleteSpendHistoryWarning =
        "Some days of Grok Build usage history couldn't be fully read yet, so spend totals may be low. HopUsage asks again on the next refresh."

    /// Spend history is best-effort and never affects the live Cursor usage mapping.
    func appendSpendLines(to lines: inout [MetricLine], accessToken: String) async -> SpendHistory? {
        guard let session = CursorUsageClient.session(from: accessToken) else {
            AppLog.warn(LogTag.plugin("cursor"), "usage events could not be prepared from the current session")
            return nil
        }
        let currentTime = now()
        let fetcher = CursorSpendHistoryFetcher(
            client: usageClient,
            store: usageHistoryStore,
            budget: spendHistoryBudget
        )
        guard let days = await fetcher.refresh(
            accessToken: accessToken,
            userID: session.userID,
            now: currentTime
        ) else {
            return nil
        }
        let pricing = await pricing()
        let rows = days.flatMap { dayStart, day in
            day.models.map { model, tokens in
                CursorUsageRow(
                    date: dayStart,
                    model: model,
                    tokens: tokens,
                    imputedCostDollars: pricing.estimatedCostDollars(
                        model: model,
                        tokens: tokens,
                        applyLongContextRates: false
                    )
                )
            }
        }
        let history = CursorUsageMapper.appendSpendLines(rows: rows, now: currentTime, pricing: pricing, to: &lines)
        let partialDays = days.filter { $0.day.isPartial }.count
        if partialDays > 0 {
            AppLog.info(LogTag.plugin("cursor"), "spend history: \(partialDays) day\(partialDays == 1 ? "" : "s") without a full version yet")
        }
        return SpendHistory(usage: history, hasPartialDays: partialDays > 0)
    }

    struct SpendHistory {
        var usage: ProviderUsageHistory
        var hasPartialDays: Bool
    }
}
