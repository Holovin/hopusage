# Codex

Tracks your ChatGPT/Codex subscription limits using the login from the Codex CLI.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window usage |
| Weekly | 7-day window usage |
| Rate Limit Resets | On-demand rate-limit reset credits, shown as a count (e.g. `2 available`) with a colored dot for the soonest expiry (and the time left after a yellow or red one, e.g. `● 2d 21h · 1 available`); hover the value for a timeline of each credit's expiry |
| Extra Usage | Flex credits, shown verbatim as dollars + credits (e.g. `$31.84 · 796 credits`). Fork: at zero credits the row is hidden from the card even while it is on in Customize, and comes back with the first credit |
| Usage Trend | A day-by-day sparkline of tokens over the last 30 days |
| Today / Yesterday / Last 30 Days | Local spend, as cost, tokens, or both (see below) |
| API Usage | Fork: the OpenAI API organization's billed spend this period, with a per-project breakdown on hover. Needs an Admin key (see below); below the caret by default |

When Codex reports your plan name, HopUsage shows it in the card's header.

### Early resets

Fork: when Codex resets a limit before its scheduled time, the card's header says so beside the name:
`• Reset was 14:20` (`Wed 14:20` on a later day, `15 Feb 14:20` after a week).

- The note stays until you have had it on screen in the popover, however many background refreshes
  or app restarts pass. After that it goes away once a limit that was reset is above 0% again; while
  it reads 0%, the note stays.
- It counts as a reset when usage drops by more than 1 point over 5 minutes before the scheduled
  reset — the same rule as the Server Resets alert, whose toggle doesn't affect the note. Using a reset
  credit or upgrading the plan looks the same to HopUsage and shows the note too. Switching accounts
  doesn't.
- The time is when HopUsage noticed the reset, or the start of the new window when Codex reports one
  that began since the previous refresh.

### Plan names

Pro plans use the current names **Pro 100**, **Pro 200**, and **Pro 500** instead of the older usage multipliers.

| Usage API plan | Display name |
|---|---|
| `prolite` | Pro 100 |
| `pro` | Pro 200 |
| `promax` | Pro 500 |
| `self_serve_business_prolite` | Business Premium |

The Pro names match [OpenAI's published plan names](https://learn.chatgpt.com/docs/dots#access).
The Pro identifier mappings were verified against OpenAI's ChatGPT desktop app version 26.928.21956 (build 12404).
Other Business/team plans keep their existing names; unfamiliar plan identifiers keep a readable name.
If Codex reports only a 7-day window, it maps to Weekly without inventing a 5-hour Session meter.

## Where credentials come from

Sign in once with the Codex CLI (`codex`); HopUsage reads the same auth files (`$CODEX_HOME` respected) with a Keychain fallback. The first Keychain read can ask you to grant HopUsage access; choosing **Always Allow** authorizes the signed app for later background reads. macOS may ask once more after Codex renews its Keychain login. If you choose **Deny**, HopUsage stops asking until you refresh manually. Tokens refresh automatically and rotate back into the same auth file or Keychain item they came from.

The Keychain fallback selects the Codex CLI item for `$CODEX_HOME` (or `~/.codex` when unset), including when that home is a symlink. Other Codex homes can have separate Keychain logins; HopUsage does not pick an unrelated item just because it has the same service name.

### Codex Swap accounts

HopUsage shows accounts saved by [Codex Swap (`xswap`)](https://github.com/maddada/codex-swap).
Each account and workspace gets its own card, labeled with its alias and email. Cards and pins stay
with the same account when you switch the default login. Restart HopUsage after adding, removing,
or renaming an account. Custom locations set with `XSWAP_HOME` or `XDG_DATA_HOME` are supported.
Upgrading from a version without Swap support refreshes saved shell settings before account discovery.

- Matching file, Keychain, and Swap logins share a card. If one expires, HopUsage tries another
  login for that account. Keychain-only accounts and Swap custom main homes are included, even
  when they have no saved Swap slot. Keychain reads run in the background.
- HopUsage only reads Swap credentials; Codex handles renewing them. If a card needs a login,
  run `xswap run <account>` or `xswap login <account>`, then refresh HopUsage.
- Concurrent `xswap run` sessions are supported. Close Codex sessions before using `xswap switch`
  to change the global login, as required by Swap.

### Other Codex homes and pi logins

HopUsage also finds signed-in accounts in `CODEX_HOME`, `~/.codex`, `~/.config/codex`, sibling
`~/.codex-*` folders, sibling `~/.config/codex-*` folders, and pi's `auth.json` (`openai-codex`,
`openai-codex-2`, …). Logins are matched by ChatGPT workspace and email, so two users in the same
workspace remain separate cards, and the same account signed in through several homes and pi shares
one card, named by its xswap alias, then its pi label, then its workspace and email (a pi login without a label uses its email alone). A login held only
in the Keychain counts as an account too. A single account keeps the plain Codex card, which still
uses a login found only in a sibling home or in pi, and counts that home's session logs in its
spend tiles. Restart HopUsage after adding or removing a login.

A card renews the token in its own Codex homes the way the plain Codex card does, so an account you
only use through a second home keeps working between sessions; the plain card does the same for a
lone sibling home. Logins that belong to xswap, pi, or the Keychain are read as they are: HopUsage
never rotates those tokens, even when `CODEX_HOME` is a link to a home xswap manages or points at an
xswap slot that names no account. A `CODEX_HOME` outside xswap's homes renews like any other own home. Every source is re-read on each refresh, a login another tool
changed mid-refresh is left untouched (a renewed token that could not be saved still serves that
refresh), and each card tries every matching login. If a read-only login has expired, use that
account once in xswap or pi so the tool renews its own token, then refresh HopUsage.

### Whose spending goes on which card

Codex session logs don't say which account ran them, so HopUsage goes by folder: each Codex home's
spending goes to the account signed in to that home right now.

- An `xswap run` account home counts for its own account.
- The main home (`~/.codex` or `$CODEX_HOME`) counts for whoever is signed in there now. After
  `xswap switch`, that folder's whole history moves to the new account, and the old account's card
  stops showing it on the next refresh.
- Swap's **share history** option makes an account home reuse the main home's session folder instead
  of keeping its own. Those sessions live in one place, so they count once, for the main home's account.
  Share history is not fully supported: after `xswap switch`, the old account's card can keep showing
  the spending it had before the switch, so the same spend appears on two cards.
- A home whose login names no account counts for the account xswap registered there, or for the
  Keychain login in the main home. Without either, it counts for no card.
- pi spending goes to the account in pi's `openai-codex` login; after changing that login, restart
  HopUsage. OpenCode spending goes to the account signed in to the main home.

With one account, all of this lands on its single card. Live limits and reset-credit actions work on
every card regardless.

## The spend tiles

Copied sessions count once per card; a session copied into two accounts' folders counts on both. Synced history must match the card's account and workspace.

**Customize → Codex → Cost Estimates → Fallback Model** optionally estimates usage that has no known price. The default is **None**. Choose a public model to use its rates for those estimates, whether the usage came from Codex's own logs, pi, or OpenCode; known model prices, recorded costs, and free auto-review remain unchanged. The existing unknown-model warning and tooltip remain visible when a fallback is used. Switching the choice recalculates local history without changing the model Codex runs. See [model pricing](../pricing.md) for details.

Today / Yesterday / Last 30 Days are computed **locally**: HopUsage reads the Codex CLI's session rollouts under `~/.codex/sessions/` and `archived_sessions/` (or `$CODEX_HOME`) itself — no external tools needed. Symlinks are followed, so a Codex home linked into a synced location (say, a Dropbox folder) is read all the same. Codex usage from the [pi](https://github.com/earendil-works/pi) coding agent counts too: HopUsage reads pi's session logs under `~/.pi/agent/sessions/` (or `$PI_CODING_AGENT_SESSION_DIR`, or `$PI_CODING_AGENT_DIR/sessions`) and folds any Codex usage there into the same tiles and trend. The same applies when OpenCode uses its built-in ChatGPT Pro/Plus OAuth login: HopUsage reads the `openai` rows from OpenCode's local database — including OpenCode 2's newer logs — and attributes them to Codex. Newer OpenCode 2 logs only count from after that ChatGPT login; older OpenCode logs still count as before. OpenCode keeps a separate database and login per release channel (stable and preview), and each one is judged by its own login — a preview channel on ChatGPT still counts when the stable channel uses an API key, and vice versa. OpenCode API-key traffic is not included. Days are grouped in your Mac's local time zone, so they line up with your own calendar. Each period is one tile showing cost and tokens together (`$4.08 · 1.2M tokens`); a day with no usage reads **No data** rather than a misleading `$0.00 · 0 tokens` — the same as every other spend-tracking provider. The live Session and Weekly meters are unaffected. The dollars are estimated from token counts at API rates (hovering a value says "Estimated locally, so it may be off") using the shared [model pricing](../pricing.md); sessions that ran on the fast/priority or Ultrafast service tier — as recorded in each session's own log — use the corresponding rates for exactly those turns. Older logs without tier metadata, and everything else, price at standard rates; the current `config.toml` setting is not consulted, so flipping the tier never reprices past days. Auto-review keeps its `codex-auto-review` name and measured tokens. Requests from October 6, 2026 at 00:00 UTC cost $0, following the calendar date of [OpenAI’s announcement](https://x.com/thsottiaux/status/2107368734981517634); earlier requests retain the previous dated model estimates. The same cutoff applies to native Codex logs, pi, and OpenCode. Auto-review remains a separate model entry even when a period combines earlier paid estimates with free requests, and a selected fallback model never charges for those free requests. Luna Reserve usage keeps its `gpt-reserve` name the same way, priced at GPT-5.6 Luna rates. The token counts themselves are measured. Subagent and forked sessions copy their parent session's token history into their own log; HopUsage recognizes those copies and counts each token once, no matter how many subagents a session spawns. No log data leaves your Mac.

Large session files are read in small chunks instead of being loaded into memory. Unusually large
individual records are skipped and logged; local spend can be incomplete if a skipped record contained usage.

For supported GPT-5.4, GPT-5.5, GPT-5.6, and GPT-6 models, requests above 272k input tokens use OpenAI's long-context rates for the whole request (GPT-6.3 Astra has no long-context rate yet). These Codex-specific request rules apply consistently to native Codex logs and zero-cost Codex OAuth usage imported from pi or OpenCode. Daybreak Blue usage is priced as GPT-5.6 Sol, matching OpenAI's published alias and Daybreak pricing. Cached input uses the published cache-read discount when the pricing source provides one; otherwise it is estimated at the full input rate. Fast/priority estimates use each model's published Codex multiplier (for example, GPT-5.5 uses 2.5×); Ultrafast is 6× for GPT-6 Astra and GPT-6.1 Sol, 3× for GPT-6.2 Sol and GPT-6.2 Astra through February 28, 2027 (6× from March 1, Pacific time), and uses the Fast multiplier for other models. Model names ending in `-fast` are normalized to their unscaled base rate before that multiplier is applied once.

## API Usage

Fork: each Codex account can show what an OpenAI API organization has spent, separate from the ChatGPT
subscription the rest of the card tracks. The row shows dollars billed since the period started plus
completion tokens; hover it for each project's name, dollars, share, and tokens (the top five by name,
the rest as Other). The dollars are OpenAI's own billed amounts, not an estimate.

- **Key:** the usage endpoints only accept an **Admin key** (`sk-admin-…`), created by the organization
  owner at [platform.openai.com/settings/organization/admin-keys](https://platform.openai.com/settings/organization/admin-keys).
  Add it in **Customize → Codex → OpenAI Admin Key**. Each Codex account has its own key, saved at
  `~/.config/hopusage/openai-api/<card id>.json`. Without a key the row reads "No data". An Admin key can
  manage the whole organization, not just read usage, so keep it private.
- **Period:** starts on **Customize → Codex → API Usage → Period Starts On** (the 1st by default), for
  example when the organization's monthly credit grant renews. A month without that day starts on its
  last day.
- **Refresh:** OpenAI reports these numbers per day and with a delay, so the row is fetched at most once
  per **Customize → Codex → API Usage → Refresh Every** (2 hours by default) and keeps its last result in
  between. Saving a key or changing the period start fetches right away.
- Key, period, and interval are all set per Codex account.
- **Errors:** a failed fetch keeps the last result and shows a warning on the Codex card, with the reason
  in the log. If tokens or project names can't be read, the row still shows dollars, or project ids. A
  page list that repeats a cursor, stops without one, or runs past the page limit counts as a failed fetch
  rather than a partial or double-counted total.
- **Rate limits:** when OpenAI answers 429, the log records OpenAI's error code (`rate_limit_exceeded`
  for a rate limit, `insufficient_quota` for an exhausted quota) and its `Retry-After`, never the error
  message. The row is asked for again after `Retry-After`, or 15 minutes without one, instead of waiting
  out the refresh interval. A single rate limit while a result is on screen keeps that result without a
  warning; a second one in a row, a 429 with nothing to show yet, or an exhausted quota shows the warning.

Calls, each with the Admin key against `https://api.openai.com/v1/organization` and following the page
cursor: `GET /costs` and `GET /usage/completions` (both `bucket_width=1d&group_by=project_id`, since the
period start), and `GET /projects?include_archived=true` for names (at most once a day).

## Troubleshooting

- **"Not logged in"** — run `codex` and sign in, then refresh.
- **A Codex Swap account needs login**: run `xswap login <account>` for the named account, then refresh.
- **A pi-only account needs login**: use that account in pi to renew its token, then refresh HopUsage.
- **API-key-only setups** can't read subscription usage — sign in with your ChatGPT account instead.
- **Spend tiles show "No data"** — HopUsage found no qualifying Codex usage in Codex, pi, or OpenCode logs from the last 30 days. If your Codex home lives somewhere custom, set `CODEX_HOME` so both the Codex CLI and HopUsage look in the same place.
- **OpenCode usage is missing** — OpenCode must currently have an `openai` OAuth credential in
  `auth.json` or, on OpenCode 2, in that channel's `credential` table. An OpenAI API key is
  deliberately excluded from Codex subscription totals. Logging out of OpenCode 2 stops attribution
  for that channel even though the older `auth.json` entry stays on disk.

## Under the hood

`GET https://chatgpt.com/backend-api/wham/usage` with the Codex OAuth token; refresh via `auth.openai.com`. A 401/403 triggers one token refresh and retry. Session and Weekly are classified by each usage window's duration rather than by its primary/secondary slot. This matters when Codex temporarily removes one limit and moves the remaining weekly window into the primary slot. Payloads without a recognized duration retain the primary-as-Session and secondary-as-Weekly compatibility fallback; response headers fill percentages missing from the corresponding window.

For Codex Swap cards, a 401/403 instead tries the next matching access token without refreshing tokens.
Credential changes while a request is pending discard that result and retry from current matching
logins. The reset-credit action is also bound to its card's account, including after a default switch.

Fork: the model-specific limits in the same response's `additional_rate_limits` array (GPT-5.3-Codex-Spark's Spark and Spark Weekly) are no longer shown.

HopUsage preserves Codex's reported `used_percent` verbatim. If the API reports 1% used for an untouched window, the row reads `1% session` (`99% session` in the Left view); if it reports 0%, it reads `0% session` (`100% session`). Codex rows use the normal reset label rather than inferring a special "Not started" state. Fork: while Session or Weekly reads 0% used, the row shows no reset time. Codex starts a window on first use and until then reports a reset a full window away, so the time would move with every refresh; it appears once usage reaches 1%. Burn-rate pacing still waits until enough of the window has elapsed — and until something has actually been used — to make a useful projection.

The "Rate Limit Resets" row shows the on-demand reset-credit count, e.g. `2 available`, with a colored dot for the soonest credit's expiry — blue beyond a week, yellow within a week, red within 48 hours. A yellow or red dot is also followed by the time left, in the dot's color, e.g. `● 2d 21h · 1 available`. HopUsage also makes a best-effort `GET https://chatgpt.com/backend-api/wham/rate-limit-reset-credits` call — the dedicated endpoint that lists each credit's expiry — and surfaces those in a popover when you hover the value: a timeline of each reset, soonest-first — a numbered color dot, its name (always `Full Reset`, since a ChatGPT reset refills both windows), the exact expiry time (`12 Jul 17:30`, or `Wed 17:30` under 7 days away), and the countdown to it (`12d 18h`, or `3m 12d` once it is a month or more away) on the trailing edge. Fork: when no credits are available, the row is hidden from the card even while it is on in Customize; HopUsage keeps checking, and the row comes back with the next credit. If the dedicated call fails, the row falls back to the count embedded in the usage body (`rate_limit_reset_credits.available_count`); since that body carries no per-credit expiries, the popover states the count (`N available`) and notes that expiry times are unavailable rather than implying there are none.

### Using a reset from the popover

> **Fork note:** spending a reset from the popover is switched off in this fork (`ResetClaims.isEnabled`).
> The popover only lists the credits; there is no **Use** button. Use a credit from the Codex CLI
> instead. The rest of this section describes the original behavior.

You can also spend a reset credit right from that popover — the same claim the Codex CLI's "Usage limit resets" picker performs. Hover a credit in the timeline and a **Use** button appears; clicking it expands that credit into an inline confirmation ("Immediately reset your usage limits. This can't be undone.") with **Reset** / **Cancel**. Confirming claims that exact credit and immediately resets your 5-hour and weekly windows; the app then refreshes Codex so the meters and the remaining count reflect it before the success line ("Reset claimed. Enjoy!") appears.

Safeguards, because a claim is irreversible:

- Claiming is always a deliberate two-click flow behind the hover popover — nothing is ever claimed automatically.
- Each claim targets one explicit credit (re-matched against a fresh credit list at claim time) and carries an idempotency key, so a retry after a network error can never spend a second credit.
- If the credit was meanwhile used elsewhere (CLI or web) the popover says it's no longer available and refreshes; if your usage doesn't need a reset, Codex refuses without spending the credit and the popover says so. After a claim resets usage, the remaining Use buttons disable ("nothing to reset") until the popover is reopened.

### Slow Local History

Live quota refreshes wait at most five seconds for local token-history processing. If a large archive
takes longer, quota still updates and the card shows a history-updating notice. One scan per provider
continues in the background; a later refresh collects its result. Previously loaded history is retained
while waiting. Pending history does not show a premature "No usage data" badge.
A fresh launch may show quota before history appears. Network and authentication
failures still use the normal stale-data handling.
