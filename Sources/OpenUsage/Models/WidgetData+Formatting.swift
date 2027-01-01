import Foundation

extension WidgetData {
    /// Primary value string for the menu bar and unbounded rows. Returns the no-data
    /// marker when no real metric backs the tile, so no surface can print the descriptor's placeholder
    /// sample numbers as if they were measured usage.
    var valueText: String {
        guard hasData else { return Self.noDataHeadline }
        if let valueTextOverride { return valueTextOverride }
        // A `.values` row's primary reading is its first selected value; meters fall through to the
        // bounded/`used` formatting.
        if let first = selectedValues.first {
            return (valuePrefix ?? "") + MetricFormatter.number(first.number, kind: first.kind, style: .row, currencyCode: first.currencyCode)
        }
        return (valuePrefix ?? "") + format(displayedValue)
    }

    /// The menu-bar (tray) reading: bounded metrics stay unit-aware (percent meters as %, dollar meters
    /// as compact dollars, count meters as compact counts) while still honoring the global Used/Left
    /// mode through `displayedValue`. Unbounded rows show their selected value compacted through the same
    /// formatter the popover uses. A status badge with no number (e.g. Grok "Disabled") shows its text
    /// rather than a misleading "0".
    var menuBarValue: String {
        guard hasData else { return valueText }
        if let limit, limit > 0 {
            if kind == .percent {
                // Percent is the only bounded unit that should collapse to a tray percentage. Clamp both
                // ends so a provider sample can never print "-5%" or "105%" beside the icon.
                let percent = min(100, max(0, Int((displayedValue / limit * 100).rounded())))
                return "\(percent)%"
            }
            return MetricFormatter.number(displayedValue, kind: kind, style: .tray, currencyCode: currencyCode)
        }
        if let first = selectedValues.first {
            if let traySuffix, first.kind == .count {
                return "\(MetricFormatter.number(first.number, kind: .count, style: .tray)) \(traySuffix)"
            }
            return MetricFormatter.string(for: first, style: .tray)
        }
        if let valueTextOverride { return valueTextOverride }
        let number = MetricFormatter.number(displayedValue, kind: kind, style: .tray, currencyCode: currencyCode)
        if kind == .count, let countSuffix { return "\(number) \(countSuffix)" }
        return number
    }

    /// Large headline on bounded tiles (e.g. `95% left`, `5% used`).
    var boundedHeadline: String {
        if let valueTextOverride {
            return valueTextOverride
        }
        // The unit (e.g. "credits") belongs in boundedSubtitle; the headline carries the mode word.
        // `WidgetDisplayMode.label` is the single source for "Used"/"Left", so there's no second copy.
        return "\(valueText) \(displayMode.label.lowercased())"
    }

    /// Fork: the headline of a bar row that shows no title line — the metric's name replaces the
    /// Used/Left word in both modes ("12% session", "40% Fable"); the tooltip still gives
    /// the opposite reading with its word. Falls back to `headline` without data or with an override.
    var titledHeadline: String {
        guard let parts = titledHeadlineParts else { return headline }
        return "\(parts.value) \(parts.name)"
    }

    /// Fork: displayed dollar equivalent for the current Used/Left mode (`$4.37`).
    var displayedSecondaryDollarsText: String? {
        guard let secondaryDollars else { return nil }
        let amount = displayMode == .remaining
            ? max(0, secondaryDollars.limit - secondaryDollars.used)
            : secondaryDollars.used
        return MetricFormatter.number(amount, kind: .dollars, style: .row, currencyCode: currencyCode)
    }

    /// Fork: `titledHeadline` split in two, so the row can show the name (or `· $4.37` when a dollar
    /// equivalent is carried) in gray after the value.
    var titledHeadlineParts: (value: String, name: String)? {
        guard hasData, isBounded, valueTextOverride == nil else { return nil }
        if let dollars = displayedSecondaryDollarsText {
            return (valueText, "· \(dollars)")
        }
        return (valueText, Self.headlineMetricName(title))
    }

    /// Fork: generic words go lowercase ("Session" → "session", "Claude and GPT Weekly" →
    /// "Claude and GPT weekly"); model and product names (Fable, Claude, GPT) keep their capitals.
    static func headlineMetricName(_ title: String) -> String {
        let generic: Set<String> = ["session", "weekly", "daily", "monthly", "credits", "chat",
                                    "completions", "this", "period", "extra", "usage", "total", "models"]
        return title.split(separator: " ").map { word in
            generic.contains(word.lowercased()) ? word.lowercased() : String(word)
        }.joined(separator: " ")
    }

    /// Subtitle under the bounded headline (reset timing or limit context).
    var boundedSubtitle: String? {
        if let subtitleOverride {
            return subtitleOverride
        }
        if let resetLabel {
            return resetLabel
        }
        // Any cycle-based metric (e.g. requests) shows its reset cadence when no exact reset date exists.
        if let periodDurationMs,
           let duration = Formatters.compactDuration(TimeInterval(periodDurationMs) / 1000) {
            return "in \(duration)" // Fork: no "Resets" verb, like the reset labels
        }
        switch kind {
        case .percent:
            return nil
        case .dollars:
            // Mirror the original OpenUsage panel: a bounded dollar metric's secondary line reads
            // "$<limit> limit" — no "of" prefix, and cents only when the limit isn't a whole dollar.
            guard let limit else { return nil }
            let digits = limit.rounded() == limit ? 0 : 2
            let amount = Formatters.currency(limit, fractionDigits: digits, currencyCode: currencyCode)
            return "\(amount) \(limitNoun ?? "limit")"
        case .count:
            // The unit (e.g. "credits") shows whether the count is bounded or a plain balance.
            return countSuffix
        }
    }

    /// View-facing headline for the tile: the single source the tile renders, unifying bounded and
    /// unbounded value strings. Shows an em dash when no real metric backs the tile.
    var headline: String {
        guard hasData else { return Self.noDataHeadline }
        return isBounded ? boundedHeadline : valueText
    }

    /// Right-aligned descriptive line for an unbounded row (no bar): just "<value> <word>". The word is
    /// `unboundedValueWord` when set (extras always read "1,503 left", spend rows "$12.34 spent");
    /// otherwise it falls back to the global left/used mode word.
    var unboundedDetail: String {
        guard hasData else { return Self.noDataSubtitle }
        if let valueTextOverride { return valueTextOverride }
        let selected = selectedValues
        if !selected.isEmpty {
            // One value: a lone dollar amount takes the widget's trailing word ("$4.08 spent",
            // "$1,503 left"); any other single value carries its own unit label ("1.2M tokens",
            // "2 available"). Several values join into the combined reading ("$4.08 · 1.2M tokens").
            if selected.count == 1 {
                let value = selected[0]
                if value.kind == .dollars, let word = unboundedValueWord {
                    return "\(MetricFormatter.number(value.number, kind: .dollars, style: .row, currencyCode: value.currencyCode)) \(word)"
                }
                return MetricFormatter.string(for: value, style: .row)
            }
            return selected.map { MetricFormatter.string(for: $0, style: .row) }.joined(separator: " · ")
        }
        // Fallback for an unbounded row without typed values: "<value> <suffix> <word>".
        let word = unboundedValueWord ?? displayMode.label.lowercased()
        if kind == .count, let countSuffix {
            return "\(valueText) \(countSuffix) \(word)"
        }
        return "\(valueText) \(word)"
    }

    /// True when this period used at least one model without known pricing, even if its cost was
    /// estimated with a fallback. Drives the spend tile's label warning triangle.
    var hasUnknownModels: Bool {
        hasData && !unknownModels.isEmpty
    }

    /// Hover copy for the unknown-model warning triangle: a header naming the problem, then each unpriced
    /// model on its own line. Singular/plural header to read naturally. `nil` when every model has
    /// known pricing, so the triangle and its tooltip stay off.
    var unknownModelTooltip: String? {
        guard hasUnknownModels else { return nil }
        let header = unknownModels.count == 1 ? "Unknown model found" : "Unknown models found"
        return ([header] + unknownModels.map { "- \($0)" }).joined(separator: "\n")
    }

    /// Secondary line under an unbounded row's detail (e.g. "on-device estimate"); nil with no real data.
    var unboundedSubtitle: String? {
        guard hasData else { return nil }
        return subtitleOverride
    }

    /// Full, un-abbreviated values for the row's hover tooltip — the exact numbers the compact row
    /// shortens (e.g. "$2,059.07 · 1,506,025,363"). `nil` when nothing is abbreviated and there is no
    /// source note, so a row like "2" or "$30.88 · 772 credits" gets no redundant tooltip.
    var unboundedTooltip: String? {
        guard hasData else { return nil }
        let selected = selectedValues
        guard selected.contains(where: { abs($0.number) >= 1000 }) || unboundedTooltipNote != nil else { return nil }
        return selected.map { MetricFormatter.string(for: $0, style: .full) }.joined(separator: " · ")
    }

    /// Hover text for an unbounded row's **value** (and the expiry-warning icon): the per-credit expiry
    /// breakdown on a reset-credit row, else the exact figures the compact value shortens plus any
    /// source note. `nil` for a small, already-full, non-zero row with no note.
    var unboundedValueTooltip: String? {
        // The reset-credit row's per-credit expiry breakdown takes precedence (it's the whole point of
        // hovering "2 available"); its tiny count never has a figures tooltip anyway.
        if let expiry = expiryTooltip { return expiry }
        if isZeroUsage && isUsagePeriod {
            return (["No usage in this period"] + [unboundedTooltipNote].compactMap { $0 }).joined(separator: "\n")
        }
        if let figures = unboundedTooltip {
            return ([figures] + [unboundedTooltipNote].compactMap { $0 }).joined(separator: "\n")
        }
        // The "no usage" note only fits a spend period (Today / Yesterday / Last 30 Days), where a zero
        // genuinely means nothing was used. A balance row that reads 0 (Codex Rate Limit Resets, an
        // exhausted Extra Usage credit) is depleted, not idle, so it gets no note.
        return nil
    }

    private var unboundedTooltipNote: String? {
        infoNote ?? valueTooltipNote
    }

    var resetLabel: String? {
        guard let resetsAt else { return nil }
        return Formatters.resetRelativeLabel(until: resetsAt)
    }

    /// Bounded/fallback formatting, delegated to the shared formatter so the popover and tray always
    /// agree. Unbounded `.values` rows format their values directly (`unboundedDetail`).
    func format(_ value: Double) -> String {
        MetricFormatter.number(value, kind: kind, style: .full, currencyCode: currencyCode)
    }
}
