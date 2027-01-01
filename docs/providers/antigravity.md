# Antigravity

Tracks pool quotas for Antigravity (Google's AI IDE) using credentials the app or the `agy` CLI already stored on your Mac.

## What it tracks

Antigravity reports two shared quota pools, each with a rolling 5-hour and a weekly window:

| Metric | Meaning |
|---|---|
| Session | The shared Gemini pool, rolling 5-hour window |
| Weekly | The same Gemini pool's weekly window |
| Other | The shared non-Gemini pool (Claude, GPT-OSS, …), rolling 5-hour window |
| Other Weekly | The same non-Gemini pool's weekly window |
| Usage Trend | Daily token usage from local Antigravity conversations |
| Today / Yesterday / Last 30 Days | Local token usage and estimated API-equivalent spend |

When Antigravity reports your subscription tier (such as `Pro` or `Ultra`), HopUsage shows it in the card's header.

The shared Gemini pool is named Session and Weekly to match the other providers' rows. Every Gemini model, including Gemini 4 Argon, Neon, Hydrogen, and Carbon, draws from it; Antigravity no longer reports a separate Argon quota. The shared non-Gemini pool — Antigravity's own "Claude and GPT models" group — is named Other and Other Weekly. The quota API reports fractions, while token usage and estimated spend come separately from local conversation databases.

While a pool's rolling 5-hour window has no usage yet, that meter shows no reset time (fork). The weekly meters always show a normal reset time.

## Where credentials come from

HopUsage never asks for a token — it reads what Antigravity already has:

- **Antigravity running** — HopUsage talks to the app's local language server (the richest source).
- **App closed** — it falls back to the OAuth token Antigravity / `agy` store in your macOS Keychain and queries Google's Cloud Code API. An expired token is refreshed automatically (HopUsage never writes back to Antigravity's own keychain item). Its short-lived cache is reused only while the same Keychain login is present and readable.

If neither is available you'll see *Start Antigravity or run `agy` and try again.*

## Spend and usage history

HopUsage reads generation token counts, including the fixed system prompt, from every `~/.gemini/antigravity*/conversations` store (the `agy` CLI, the Antigravity IDE, the Antigravity 2.0 app, and ACP sessions) and estimates their API-equivalent cost using the shared [model pricing](../pricing.md). Today, Yesterday, and Last 30 Days contribute to the Total Spend card alongside the other providers. These are estimates, not charges from your Antigravity subscription, and conversation data never leaves your Mac. Previously scanned conversations are reused on refresh, so only new generation records need to be read.

When the model picker is on its default, Antigravity logs a placeholder ID (`gemini-default`, `gemini-pro-default`) and records the model that actually served the turn as a display label such as "Gemini 3.1 Pro (High)". HopUsage prices those turns by that label, falling back to the placeholder ID when the label has no known rate (`gemini-pro-default` prices as Gemini 3.1 Pro). Anything that still cannot be priced remains visible in the unknown-models warning.

The model breakdown groups by model family: effort variants such as `gemini-3.1-pro-low`, display labels, and placeholder IDs all count under one `gemini-3.1-pro` row, since they bill at the same rate. Names HopUsage cannot map keep their raw text. Prompt-context records that carry no model and no generated tokens are not generations and are ignored.

Subagents that Antigravity launches with a model tier (`flash_lite`, `flash`, `pro`) are logged with a `-tiered` model ID, such as `gemini-3.7-flash-tiered`. That is the same model at the same rate, so it counts under the base model's row.

Gemini 4 Argon, Neon, Hydrogen, and Carbon use the bundled [Gemini 4 API rates](../pricing.md); their trial, preview, effort, and subagent variants share one breakdown row per model, such as `gemini-4-neon`. Pricing updates also restore token counts and estimated spend for previously scanned local conversations on refresh.

HopUsage reads each database directly and processes one generation at a time. It checks the
steps table for a date only when the generation has no usable timestamp. If a step arrives later,
HopUsage checks the pending entries again when the database changes and counts each one once.

Each generation is dated by its own timestamp. One without a timestamp is placed on the day of the first conversation step it lists, the way [ccusage](https://ccusage.com/guide/) reads it. A conversation has several steps per generation (tool calls and their results), so a generation's own number doesn't point to its step; following its list keeps long conversations' recent usage on the right day. Older records without that list fall back to the step with the generation's number.

The transcript logs don't include token accounting, so they aren't used. Missing or unpriced models aren't assigned an invented price, and generation records over 32 MB are skipped with a warning to keep memory usage bounded.

## Troubleshooting

- **"Start Antigravity or run `agy`…"** — sign in to the Antigravity app (or run `agy`) so a usable token exists, then refresh.
- **"Couldn't read Antigravity credentials…"** — unlock Keychain or sign in to Antigravity again. HopUsage will not use its cached access token until the current login can be verified.
- **The weekly meters show "No data"** — your Antigravity build doesn't expose the quota-summary endpoint yet (only newer builds do). The 5-hour meters still work from the older endpoints; updating Antigravity brings the weekly meters back.
- **Where did Argon Weekly go?** — Antigravity folded Argon into the shared Gemini pool, so its usage now shows in Session and Weekly.
- **A meter shows "No data"** — that pool/window wasn't in the latest response (some tiers only report certain windows). The other meters still update.
- **Spend or usage history shows "No data"** — Antigravity hasn't written usable conversation databases yet. Run an Antigravity or `agy` session, then refresh.
- **Where did the Gemini Pro and Flash meters go?** — merged: both models draw from the one shared Gemini pool, which is now the single Session meter.
- **Quotas look full after heavy use** — the 5-hour windows reset on a rolling basis and the weekly windows once a week; the reset time is shown on each meter.

## Under the hood

Best source first: the local language server discovered by scanning for the `language_server` / `agy` process and reading its CSRF token and listening ports; then Google Cloud Code using the Keychain token, refreshed via Google OAuth when needed. HopUsage binds its short-lived refreshed-token cache to a one-way fingerprint of the current Keychain refresh credential. Logout, account changes, legacy caches, and expired or malformed entries cannot reuse a previous account's access token. On each source HopUsage asks the quota-summary endpoint first (`RetrieveUserQuotaSummary` on the language server, `v1internal:retrieveUserQuotaSummary` on Cloud Code).

For the quota summary, Cloud Code asks the daily host (`daily-cloudcode-pa`) first, because production (`cloudcode-pa`) can report a Gemini window as untouched while the daily host has the live counter. When the daily answer has all four shared-pool windows, that answer is used and production isn't asked. Otherwise, including when the daily host fails or rejects the sign-in, HopUsage also asks production and combines the two answers, because one host can leave out a whole pool (for example, return only the Other meters). The daily answer wins where both report the same window. Usage is kept to a fraction of a percent, so a lightly used window doesn't read as untouched. A window neither host reports shows **No data** for that refresh. Other Cloud Code requests try production first, then the daily endpoint after a network error or an error response other than a sign-in rejection.

The four shared-pool windows use their known bucket IDs; any other bucket is skipped with a warning.

Builds without the summary endpoint fall back to the legacy per-model endpoints (`GetUserStatus` / `GetCommandModelConfigs` locally, `fetchAvailableModels` / `retrieveUserQuota` remotely). Their shared-pool quotas are merged by keeping each pool's worst remaining fraction. The plan name prefers Antigravity's own `userTier` over the inherited Windsurf plan field. With the app closed, the plan comes from Cloud Code's `loadCodeAssist`, called the way the Antigravity app calls it — its client metadata and User-Agent — because Google leaves out your tier for any other caller; a known `paidTier.id` (Pro, Ultra, Ultra Lite) wins over the tier's display name. Spend history comes from the generation-accounting protobuf records in each local conversation database.

Thanks to [FelixIsaac](https://github.com/FelixIsaac) for identifying the conversation-database source and contributing the original SQLite/protobuf implementation in [issue #1120](https://github.com/robinebers/openusage/issues/1120) and [pull request #1058](https://github.com/robinebers/openusage/pull/1058).

> Reverse-engineered from the app and language-server binary; endpoints and storage may change without notice.
