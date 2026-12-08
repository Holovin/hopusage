import Foundation

/// Metrics enabled on first launch. Core quota meters and trends stay visible above the fold, while
/// balances, reset details, and spend-history rows are enabled but tucked behind each provider's caret.
/// `LayoutStore` filters this to whatever the active registry actually knows, so registries that don't
/// define an ID (e.g. the test fixtures) silently ignore it. The provider-section order isn't seeded
/// here: an empty saved order reconciles to plain registry order in `LayoutStore`.
enum DefaultLayout {
    /// Account cards inherit their family's existing defaults. Keep the migration baseline unexpanded
    /// so a newly discovered card also receives its metrics on an existing installation.
    static func expandingAccounts(_ metricIDs: [String], providerIDs: [String]) -> [String] {
        metricIDs.flatMap { metricID -> [String] in
            guard let separator = metricID.firstIndex(of: ".") else { return [metricID] }
            let family = String(metricID[..<separator])
            let suffix = metricID[separator...]
            let additionalIDs = providerIDs.filter {
                $0 != family && ProviderAccountID.family(of: $0) == family
            }
            return [metricID] + additionalIDs.map { "\($0)\(suffix)" }
        }
    }

    static let metricIDs: [String] = [
        "antigravity.geminiPro", "antigravity.geminiWeekly",
        "antigravity.claude", "antigravity.claudeWeekly",
        "antigravity.trend", "antigravity.today", "antigravity.yesterday", "antigravity.last30",

        "claude.session", "claude.weekly", "claude.fable", "claude.trend",
        "claude.extra", "claude.rateLimitResets", "claude.today", "claude.yesterday", "claude.last30",

        "codex.session", "codex.weekly", "codex.spark", "codex.sparkWeekly", "codex.trend",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30", "codex.apiUsage",

        "cursor.usage", "cursor.auto", "cursor.api", "cursor.grokBot", "cursor.trend",
        "cursor.onDemand", "cursor.today", "cursor.yesterday", "cursor.last30",

        "copilot.premium", "copilot.extra", "copilot.orgCredits", "copilot.orgSpend",
        "copilot.chat", "copilot.completions",

        // Copilot (CLI/Desktop): Credits, Today, Yesterday, Usage Trend, and This Period; the other
        // meters and Last 30 Days are opt-in.
        "copilot-cli.premium", "copilot-cli.today", "copilot-cli.yesterday", "copilot-cli.trend", "copilot-cli.period",

        "devin.daily", "devin.weekly", "devin.extra",

        "grok.weekly", "grok.trend",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",

        "ollama.session", "ollama.weekly", "ollama.monthly", "ollama.purchasedCredits",

        "opencode.session", "opencode.weekly", "opencode.monthly", "opencode.trend",
        "opencode.today", "opencode.yesterday", "opencode.last30",

        "openrouter.credits", "openrouter.balance",
        "openrouter.today", "openrouter.week", "openrouter.month", "openrouter.keyLimit",

        "zai.session", "zai.weekly", "zai.webSearches"
    ]

    /// Frozen snapshot of the default-on metrics from the release that introduced default seeding.
    /// Existing users without a seeded-defaults key are treated as if these were already offered, so
    /// past opt-outs stay off while future additions to `metricIDs` can appear automatically once.
    static let migrationBaselineMetricIDs: [String] = [
        "claude.session", "claude.weekly", "claude.trend",
        "claude.extra", "claude.today", "claude.yesterday", "claude.last30",

        "codex.session", "codex.weekly", "codex.trend",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30",

        "devin.daily", "devin.weekly", "devin.extra",

        "grok.creditsUsed", "grok.trend",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",

        "cursor.usage", "cursor.auto", "cursor.api", "cursor.trend",
        "cursor.onDemand", "cursor.today", "cursor.yesterday", "cursor.last30"
    ]

    /// Metrics pinned to the menu bar on first launch. Fork: none, so a fresh install shows only the app
    /// icon and every star is the user's own choice. The original pinned two per provider.
    static let pinnedMetricIDs: [String] = []

    /// Metrics placed in the per-provider On Demand section on a fresh install. This is
    /// membership, not enablement: optional disabled rows like Cursor Requests/Credits are
    /// listed here so if the user enables them later they appear below the caret by default.
    /// Filtered to the active registry by `LayoutStore`, and only seeded on a genuinely fresh launch
    /// (existing layouts keep everything always-shown unless they reset customization).
    static let expandedMetricIDs: [String] = [
        // Antigravity: the Gemini pool pair and usage trend stay above the fold;
        // the non-Gemini pool pair and spend-history rows sit below the caret.
        "antigravity.claude", "antigravity.claudeWeekly",
        "antigravity.today", "antigravity.yesterday", "antigravity.last30",
        // Claude's core meters (Session, Weekly, Fable, Extra, Usage Trend) stay above the fold;
        // reset grants and spend-history rows sit below the caret. Fork: API Usage (off by default)
        // stays above the fold when turned on, so it isn't listed here.
        "claude.rateLimitResets", "claude.today", "claude.yesterday", "claude.last30",
        // Codex's core Session/Weekly meters and Usage Trend stay above the fold; Spark (the optional
        // model-specific limits), credits, reset details, and spend rows sit below the caret.
        "codex.spark", "codex.sparkWeekly",
        "codex.credits", "codex.rateLimitResets", "codex.today", "codex.yesterday", "codex.last30", "codex.apiUsage",
        "cursor.grokBot", "cursor.onDemand", "cursor.requests", "cursor.credits",
        "cursor.today", "cursor.yesterday", "cursor.last30",
        // Copilot: Credits (the metered premium pool) + Extra Usage stay above the fold; the org
        // billing pair (org-managed Business/Enterprise seats) and Chat + Completions sit below the
        // caret. Chat/Completions carry real counts on free only — on paid they're unlimited
        // (suppressed), so they read "No data" there.
        "copilot.orgCredits", "copilot.orgSpend", "copilot.chat", "copilot.completions",
        // Copilot (CLI/Desktop): the opt-in meters, Extra Usage, and Last 30 Days sit below the caret.
        "copilot-cli.orgCredits", "copilot-cli.orgSpend", "copilot-cli.chat", "copilot-cli.completions",
        "copilot-cli.extra", "copilot-cli.last30",
        "devin.extra",
        "grok.payAsYouGo", "grok.today", "grok.yesterday", "grok.last30",
        // Ollama: the plan meters stay above the fold; purchased credits sit below the caret.
        "ollama.purchasedCredits",
        // OpenCode: the three Go caps (Session/Weekly/Monthly) and Usage Trend stay above the fold —
        // matching every other provider — with the spend tiles (Today/Yesterday/Last 30 Days) below.
        "opencode.today", "opencode.yesterday", "opencode.last30",
        // OpenRouter: Credits meter + Balance stay above the fold; period spend and the per-key cap
        // sit below the caret.
        "openrouter.today", "openrouter.week", "openrouter.month", "openrouter.keyLimit",
        // Z.ai: Session meter stays above the fold; Web Searches (monthly count) sits below the caret.
        "zai.webSearches"
    ]
}
