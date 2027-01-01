# Claude

Tracks your Claude subscription limits using the login you already have from Claude Code or Claude Desktop.

Each account and organization gets its own Claude card with separate limits and spending. Signing in to
the same account and organization through both Claude Code and Claude Desktop still creates only one card.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window usage |
| Weekly | 7-day window usage. Fork: on plans with a separate weekly Fable limit (model-scoped window from the `limits` array), the same row shows a second bar for Fable, and its reading follows the weekly one on the same line (`12% weekly, 25% Fable`) |
| Extra Usage | Extra-usage credits spent against your monthly cap, in the account's billing currency. Titled Spend on an Enterprise plan, where it is the whole monthly bill |
| Rate Limit Resets | One-off usage-limit resets Anthropic grants (e.g. a model-launch reset for Pro and Max), shown as a count (e.g. `1 available`); hover the value for a timeline of when each must be used by |
| Usage Trend | A day-by-day sparkline of tokens over the last 30 days |
| Today / Yesterday / Last 30 Days | Local spend, as cost, tokens, or both (see below) |
| API Usage | Fork: the Anthropic API organization's billed spend this period, with a per-model breakdown on hover. Needs an Admin key (see below); off by default |

Fork: Fable is no longer a row of its own in Customize; it comes and goes with Weekly, and a plan
without a Fable limit shows Weekly alone. The separate Sonnet weekly limit is no longer shown. API Usage stays off until you enable it in Customize; once on, it is
always visible. Rate Limit Resets is on but tucked behind the caret. When Claude reports your plan name, HopUsage shows it in the card's header.
The plan comes from Anthropic's live account profile, so an upgrade (say, Max to Ultra) shows up on
the next refresh without signing in to Claude Code again. If the profile can't be read, the badge falls
back to the plan saved with your login.

## Rate limit resets

Anthropic occasionally grants free usage-limit resets — for example, one reset for Pro and Max
subscribers when a new model launches. Using one refills your session and weekly limits right away.
The Rate Limit Resets row counts the resets you have left, with a colored dot for the soonest deadline
(blue beyond a week, yellow within a week, red within 48 hours; a yellow or red dot is also followed
by the time left, e.g. `● 2d 21h · 1 available`), and hovering the value opens the same
timeline popover Codex uses. A reset whose grant has no deadline still counts, but has no date to show.
Fork: with no resets left, or on an account outside the program, the row is hidden from the card even
while it is on in Customize; HopUsage keeps checking, and the row comes back with the next reset. If Anthropic doesn't report the program at all for
your plan, or reports a reset HopUsage can't read, the row shows **No data**.

Each reset in the popover is named for what it refills: **Session** (the 5-hour limit), **Weekly** (the
weekly limits), **Full Reset** (both), or **Fable** (a reset that gives back the week for Fable).

> **Fork note:** spending a reset from the popover is switched off in this fork (`ResetClaims.isEnabled`).
> The popover only lists the resets; there is no **Use** button. Use a reset with `/rate-limit-options`
> in Claude Code. The rest of this section describes the original behavior.

To use a reset, hover a node in the popover and click **Use**, then confirm. Anthropic decides which
reset is spent (the next one it offers), and the confirm card says which limits it refills. The claim
only ever uses the login the resets were read with, never another Claude login on the Mac. If that
login is gone, nothing is sent. Afterwards HopUsage refreshes Claude right away, even during an
"Updates blocked by Anthropic" wait, so the meters and the count show the result. The popover reports
one of these:

- **Reset claimed** — your limits were refilled.
- **Your usage doesn't need a reset yet** — Anthropic refused because you aren't limited; nothing was spent.
- **That reset is no longer available** — it was used elsewhere, expired, or isn't the next one; nothing was spent.
- **Your reset may still be going through** — Anthropic took the request but couldn't confirm it yet. Check again in a minute.
- **Resets can't be used right now** — a cooldown, a paused reset, or lower-priority mode is active.
- **Couldn't reset usage** — a network or sign-in problem, or an answer HopUsage doesn't recognize. Trying again is safe: if Anthropic's answer never arrived, the retry reuses the first attempt's request id (even after reopening the popover), so it can't spend a second reset.

**Use** only appears when Anthropic says your account is eligible and names a next reset. You can
also use a reset with `/rate-limit-options` in Claude Code.

## API Usage

Fork: each Claude account can show what an Anthropic API organization has spent, separate from the
Claude subscription the rest of the card tracks. The row shows dollars billed since the period started
plus API tokens; hover it for each model's dollars, share, and tokens (the top five by name, the rest as
Other). Spend not tied to a model, like code execution, is listed under its own description. The dollars
are Anthropic's own billed amounts from the Cost API, not an estimate. Anthropic offers no endpoint for
the prepaid credit balance, so only spend is shown.

- **Key:** the Cost and Usage reports only accept an organization **Admin key** (`sk-ant-admin01-…`),
  created by an organization admin in the Claude Console under Settings → Admin Keys. Turn the row on
  in **Customize → Claude** and add the key in **Customize → Claude → Anthropic Admin Key**. Each Claude
  account has its own key, saved at `~/.config/hopusage/anthropic-api/<card id>.json`. Without a key the
  row reads "No data". An Admin key can manage the whole organization, so keep it private.
- **Period and refresh:** the same **Period Starts On** and **Refresh Every** settings as Codex's API
  Usage (the 1st and 2 hours by default), set per Claude account. Anthropic adds each UTC day once it
  ends, so today's spend shows up the next day. Saving a key or changing the period start fetches right
  away. A cancelled request does not start another wait. Late answers cannot replace a newer result.
- **Errors:** a failed fetch keeps the last result and shows a warning on the Claude card, with the
  reason in the log. If tokens can't be read, the row still shows dollars. A rate limit is asked again
  after `Retry-After`, or 15 minutes without one; a single one while a result is on screen shows no
  warning.

## Where credentials come from

Sign in with Claude Code or Claude Desktop; HopUsage reads the existing login. It checks these sources, preferring one that can read your subscription usage:

1. The macOS keychain entry Claude Code maintains (its source of truth on macOS)
2. `~/.claude/.credentials.json` (or `$CLAUDE_CONFIG_DIR/.credentials.json`)
3. Claude Desktop's encrypted login cache
4. `CLAUDE_CODE_OAUTH_TOKEN` environment variable

When multiple accounts are available, a Claude Desktop login for the card's organization takes precedence
when needed. HopUsage verifies that a credential belongs to the correct account and organization.

Claude Desktop support is read-only. HopUsage decrypts its currently valid access token using the
`Claude Safe Storage` item in your macOS Keychain. It never reads or uses Desktop's refresh token, and
never changes Desktop's config, cookies, or Keychain entry. This prevents HopUsage from invalidating
Claude Desktop's session.

Both older Desktop login caches and newer account-specific caches are supported. Account-specific
tokens must match the account currently signed in to Desktop and the card's organization. A newer
cache entry or deletion marker takes precedence over an older copy of the same login.

macOS asks before HopUsage can access that Keychain item. Choosing **Always Allow** makes later
refreshes silent. If you choose **Deny**, HopUsage stops asking until you refresh manually. If Desktop's
short-lived token expires, open Claude Desktop so it can renew the login, then refresh HopUsage.

HopUsage reads and saves Claude Code's Keychain login the same way Claude Code does, through macOS's
`security` tool. That read doesn't ask for access, and Claude Code keeps working after HopUsage saves a
renewed login.

A `CLAUDE_CODE_OAUTH_TOKEN` — usually a long-lived `claude setup-token` — can run the model but can't read your Session and Weekly limits, and it often lingers in your shell environment. So when a real keychain or file login is present, HopUsage uses that login for the live meters and keeps the environment token only as a fallback; the Session/Weekly meters no longer go blank just because that token is set. If the environment token is your *only* credential (a headless setup), it's used on its own and the spend tiles still load from local logs.

If one source holds an expired or "locked out" token, HopUsage falls back to the others — so signing in again with `claude` outside the app is picked up on the next refresh, without restarting HopUsage. Claude Code tokens are refreshed automatically; rotated tokens are written back only while the ordered login candidates still match the start of the refresh, so a newly added higher-priority login wins. Claude Desktop tokens are never refreshed or written by HopUsage.

Saving a refreshed Claude Code token updates only its access token, refresh token, and expiry in the
latest credential document. MCP logins and other Claude Code fields are preserved, including changes
made while HopUsage was refreshing.

## Claude Swap accounts

HopUsage discovers the saved accounts in Claude Swap's `~/.claude-swap-backup/sequence.json`
on launch. Each account gets a card labeled with its organization followed by its email. A login already found through Claude Code
or Desktop shares the same card when both the account and organization match. Restart HopUsage after
adding or removing a saved account.

If the default login identifies an account but has no organization ID, it remains available as a
separate default card alongside saved Swap accounts. HopUsage does not guess which saved
organization it belongs to. While multiple accounts are known, its spending covers only terminal
sessions that record no account (see below), until the login identifies its organization.

Saved accounts use the active default login when it names that exact account, followed by their own
Claude Swap session profile's Keychain entry and credential file. They
never fall back to another account's default Claude login or an environment token. The saved vault is
a final, read-only fallback. HopUsage does not rotate vault tokens or modify Claude Swap's account
list. If a vault login is stale, launch that account with `cswap run <email>`, then refresh HopUsage.
Matching Desktop credentials remain available on the merged card, including when Swap was its
original source. If a preferred login expires or is rejected, the card tries its other matching
sources. Every live credential must identify the same account and organization before supplying limits.
Logins that can read live usage are tried before logins with limited permissions, so a default login
without `user:profile` does not hide working Session and Weekly limits from a matching saved session.
Session profile credentials can renew normally, with updates saved back to that same profile.

Local spending includes Claude Swap session histories as well as the default Claude history. Shared
history is deduplicated and filtered by its recorded account and organization; entries without account
ownership in Swap session histories stay excluded when multiple accounts are known. Broader SDK and
Conductor history attribution is outside this change's scope.

## The spend tiles

Today / Yesterday / Last 30 Days are computed **locally**: HopUsage reads the Claude Code session logs under `~/.claude/projects/` and `~/.config/claude/projects/` (or `$CLAUDE_CONFIG_DIR`) itself — no external tools needed. Symlinks are followed, so a projects folder linked into a synced location (say, a Dropbox folder) is read all the same. With one known account, Claude usage from the [pi](https://github.com/earendil-works/pi) coding agent counts too: HopUsage reads pi's session logs under `~/.pi/agent/sessions/` (or `$PI_CODING_AGENT_SESSION_DIR`, or `$PI_CODING_AGENT_DIR/sessions`) and folds any Claude usage there into the same tiles and trend, so a Claude sub driven through pi still shows up here. pi records its own per-message cost, so those dollars come straight from pi rather than being re-estimated. Cowork (the Claude desktop app's agent mode) counts too: it writes the same logs into per-session folders under `~/Library/Application Support/Claude/local-agent-mode-sessions/`, and HopUsage scans those as well, so desktop agent sessions show up in the tiles alongside terminal ones. Persisted `claude -p` runs count as well. Runs made with `--no-session-persistence` cannot appear because Claude deliberately writes no session log for HopUsage to read. Advisor work recorded inside a message is counted once under the advisor's own model; the parent's main-model totals are kept separate, and ordinary iteration details are not counted again. A log's recorded fast or standard speed controls its price; HopUsage does not infer speed from the event date. Days are grouped in your Mac's local time zone, so they line up with your own calendar. Each period is one tile showing cost and tokens together (`$4.08 · 1.2M tokens`); a day with no usage reads **No data** rather than a misleading `$0.00 · 0 tokens` — the same as every other spend-tracking provider. The live Session and Weekly meters are unaffected. The dollars are estimated from token counts at API rates (hovering a value says "Estimated locally, so it may be off") using the shared [model pricing](../pricing.md); the token counts themselves are measured. No log data leaves your Mac.

Sessions that do not identify their account, including usage from pi and third-party tools such as
Conductor, count as long as HopUsage has never seen more than one Claude account. Once multiple
accounts are discovered, most unattributed usage is left out instead of being assigned to the wrong card.

The exception is plain terminal sessions. Claude Code only records the account for sessions run
through Claude Desktop or Remote Control, so ordinary `claude` sessions in the default Claude folder
(`~/.claude` or `$CLAUDE_CONFIG_DIR`) record none. These count on the card for the account Claude Code
is currently signed in to, checked again on every refresh. Sessions Claude Desktop lists as its own are left to the Desktop cards. If
you switched Claude Code to another account in the last 30 days, sessions from before the switch
also count on the current account's card. After a confirmed switch the former card drops the transferred
usage even when it has no other sessions. HopUsage checks the terminal login again after the API
billing request. A session newly listed by Desktop also leaves the former card on the next scan.
A temporary failure to read the login does not confirm a switch.

Subagent logs inherit their parent session's ownership, even when that parent is older than the
spend window. Sessions with conflicting account or organization records are excluded. HopUsage
checks each parent once per refresh and reuses unchanged ownership results, including conflicts,
across refreshes. Failed reads are retried on the next refresh, and large ownership scans stop
when the refresh is cancelled.

Claude subagents, including agents nested inside workflows, inherit their parent session's account.
Their usage appears while they run and is included in the same spend tiles. Existing workflow logs
are picked up on the next refresh; there is no need to rerun the workflow or clear the usage cache.

Local spend does not require a Claude OAuth login. If Claude Code uses an API-key gateway instead, the spend tiles and usage trend still load from its session logs; the Claude header shows **Not logged in** because the live Session and Weekly meters still require a Claude subscription login.

## Troubleshooting

- **"Not logged in"** — run `claude` and sign in to enable live subscription limits, then refresh. If you use an API-key gateway, local spend still appears whenever Claude Code has written session logs.
- **"Claude Desktop login found"** — refresh manually and choose **Always Allow** when macOS asks for access to `Claude Safe Storage`.
- **"Claude Desktop login is stale"** — open Claude Desktop so it can renew the login, then refresh HopUsage.
- **"Re-login for live usage"** (an amber warning on the Claude header) — your saved login can authenticate for inference but can't read your subscription limits, because it lacks the `user:profile` access (this is what an inference-only token from `claude setup-token` carries). Run `claude` and sign in again with your Claude account, then refresh; the spend tiles keep working in the meantime.
- **"Updates blocked by Anthropic"** (an amber warning on the Claude header) — the usage API is throttling HopUsage. It keeps the last values from the same login — including, right after a relaunch, the limits cached for the same verified account (windows that have already reset are dropped) — shows when it will retry, and backs off in the meantime. A different login starts with a fresh cache and cooldown.
- **Spend tiles show "No data"** — HopUsage found no Claude Code logs in the last 30 days. If your logs live somewhere custom, set `CLAUDE_CONFIG_DIR` so both Claude Code and HopUsage look in the same place.

## Under the hood

`GET https://api.anthropic.com/api/oauth/usage` with the selected OAuth token. The Rate Limit Resets
row comes from a separate `GET https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1`
(`cedar_ember` is Anthropic's internal name for the reset grants), the same request Claude Code makes.
Anthropic throttles that request when it's polled, so HopUsage checks it at most once an hour per
login and shows the last answer in between; a failed check keeps the previous value and tries again an
hour later (or on the next refresh, when it couldn't connect before the first answer). Fork: when Session or Weekly usage goes down before its scheduled reset (say, a reset used
with `/rate-limit-options`), the next refresh checks again right away. Token refreshes keep that cached answer; switching accounts starts a separate check. If
the login changes while a request is running, HopUsage discards the old account's answer and reloads
the current login before showing usage. Claude Code tokens refresh via `platform.claude.com/v1/oauth/token`; Claude Desktop tokens are read-only and must be renewed by Desktop itself. If a token is expired or revoked, HopUsage retries with the next credential source before reporting an error.

Using a reset sends `POST https://api.anthropic.com/api/organizations/{org}/reset_rate_limits` with the
next grant's id and a request id, the same request Claude Code sends; see
[the claim research](../research/claude-reset-grant-claim.md).

The plan badge reads `GET https://api.anthropic.com/api/oauth/profile` (the organization's `rate_limit_tier`), because the plan Claude Code saves at sign-in never updates afterwards. To stay clear of Anthropic's rate limits, that lookup runs at most once per access token — after a usage fetch has succeeded — and cards bound to a specific account reuse the profile they already fetched to verify identity, so they make no extra request. Inference-only tokens skip it entirely.

When the five-hour session window hasn't begun (the usage API reports no reset time), the Session row shows no reset time (fork). A reported reset time means the window is running, so the row always shows the reset time then — even when Anthropic's whole-percent numbers still read 0% because less than 1% has been used, which matches what Claude Code itself shows.
