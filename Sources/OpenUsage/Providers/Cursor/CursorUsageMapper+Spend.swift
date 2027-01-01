import Foundation

extension CursorUsageMapper {
    /// Append the shared Today / Yesterday / Last 30 Days spend tiles from Cursor's usage-event rows. The rows
    /// are aggregated into one local-calendar-day `DailyUsageSeries` and handed to `SpendTileMapper`
    /// — the same builder the Claude/Codex/Grok tiles use — so the output is identical apart from the
    /// source note. Cursor's costs are calculated locally from the usage-event token counts, so the dollar
    /// values carry the estimate icon. Callers only invoke this when usage history is complete, so a
    /// failure appends nothing and the tiles read "No data".
    ///
    /// Model breakdown rows group by base model, not raw slug: Cursor reports one slug per thinking
    /// effort / fast combination (`claude-opus-4-8-thinking-max`, `gpt-5.5-extra-high-fast`, …), and a
    /// panel of near-duplicate rows hides the actual ranking. The supplement's alias rules already
    /// collapse those slugs to a canonical pricing key, and `-fast` canonicals fold into their base, so
    /// the family comes from the same machinery that prices the row (ported from cursorcat's
    /// family grouping). The raw slugs survive as `variants` — the per-effort breakdown the row's
    /// tooltip shows.
    static func appendSpendLines(
        rows: [CursorUsageRow],
        now: Date,
        pricing: ModelPricing,
        to lines: inout [MetricLine]
    ) -> ProviderUsageHistory {
        let calendar = Calendar.current
        var costByDay: [String: Double] = [:]
        var tokensByDay: [String: Int] = [:]
        var modelsByDay: [String: [String: ModelAccumulator]] = [:]
        // Rows no pricing source can price (nil imputed cost) are excluded from every displayed total —
        // tokens, dollars, the trend, and the model breakdown — because mixing measured tokens with
        // unpriceable ones makes the figures incoherent (a huge token count next to a dollar figure that
        // ignores it). Their model names surface only through the warning triangle: track them per day so
        // the spend tile can warn that its figures are incomplete. Only rows that actually spent tokens
        // count — a 0-token row of an unknown model changes nothing, so it isn't worth flagging.
        var unknownModelsByDay: [String: Set<String>] = [:]
        for row in rows {
            let day = DailyUsageAccumulator.dayKey(from: row.date, calendar: calendar)
            let model = row.model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let cost = row.imputedCostDollars else {
                if row.tokens.totalTokens > 0, !model.isEmpty {
                    unknownModelsByDay[day, default: []].insert(model)
                }
                continue
            }
            costByDay[day, default: 0] += cost
            tokensByDay[day, default: 0] = tokensByDay[day, default: 0].addingSaturated(row.tokens.totalTokens)
            let modelName = model.isEmpty ? ModelUsageEntry.unattributedModelName : model
            // `-fast` folds into the base family (`gpt-5.5-extra-high-fast` -> `gpt-5.5-fast` -> `gpt-5.5`).
            let family = model.isEmpty ? modelName : pricing.familyName(for: model, stripping: ["-fast"])
            modelsByDay[day, default: [:]][family, default: ModelAccumulator()].add(
                variant: modelName,
                tokens: row.tokens.totalTokens,
                costUSD: cost
            )
        }

        // Sum raw dollars per day, then snap to whole cents once — rounding per row would accumulate
        // sub-cent drift across a busy day.
        let daily = tokensByDay.keys.sorted(by: >).map { day in
            DailyUsageEntry(
                date: day,
                totalTokens: tokensByDay[day] ?? 0,
                costUSD: ((costByDay[day] ?? 0) * 100).rounded() / 100
            )
        }
        let series = DailyUsageSeries(daily: daily)
        let modelUsage = ModelUsageSeries(daily: modelsByDay.keys.sorted(by: >).map { day in
            DailyModelUsageEntry(
                date: day,
                models: modelsByDay[day, default: [:]].map { model, accumulator in
                    accumulator.entry(model: model)
                }
            )
        })
        let history = ProviderUsageHistory(
            series: series, modelUsage: modelUsage, unknownModelsByDay: unknownModelsByDay
        )
        SpendTileMapper.appendHistory(history, to: &lines, now: now, note: "From your Grok Build usage history")
        return history
    }

    private struct ModelAccumulator {
        var tokens = 0
        var costUSD: Double?
        var variants: [String: (tokens: Int, costUSD: Double?)] = [:]

        mutating func add(variant: String, tokens: Int, costUSD: Double?) {
            self.tokens = self.tokens.addingSaturated(tokens)
            if let costUSD {
                self.costUSD = (self.costUSD ?? 0) + costUSD
            }
            let existing = variants[variant] ?? (0, nil)
            let combinedCost: Double? = costUSD.map { (existing.costUSD ?? 0) + $0 } ?? existing.costUSD
            variants[variant] = (existing.tokens + tokens, combinedCost)
        }

        func entry(model: String) -> ModelUsageEntry {
            // A single variant with the family's own name is not a breakdown — leave `variants` nil so
            // the hover tooltip falls back to plain figures.
            let list = variants.map { ModelUsageVariant(model: $0.key, totalTokens: $0.value.tokens, costUSD: $0.value.costUSD) }
            let isTrivial = list.count == 1 && list[0].model == model
            return ModelUsageEntry(model: model, totalTokens: tokens, costUSD: costUSD,
                                   variants: isTrivial ? nil : list)
        }
    }
}
