# OpenCode

Tracks your OpenCode-hosted usage — the **Go** subscription and the **Zen** pay-as-you-go gateway. Go
plan windows come from OpenCode's official usage API. Spend tiles and the usage trend still come from
OpenCode's logs already on your Mac.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | Go usage in the rolling 5-hour window, as a percent, with the reset time |
| Weekly | Go usage this week, as a percent (resets Monday UTC) |
| Monthly | Go usage this billing cycle, as a percent |
| API Balance | Fork: the workspace's Zen pay-as-you-go spend over the last 30 days (Go plan usage isn't included) and what's left on the Zen balance, e.g. "$0.04 · $5.00 left", with a per-model breakdown on hover. Needs an OpenCode API key (see below); off by default |
| Today / Yesterday / Last 30 Days | Local cost and tokens across all your OpenCode-hosted usage (Go + Zen) |
| Usage Trend | A day-by-day sparkline of tokens over the last month |

Fork: by default every row shows without the caret, in this order: the Go
meters, Today, Yesterday, Usage Trend, Last 30 Days, then API Balance.

When you have the Go subscription, HopUsage shows "Go" in the card's header.

The Session / Weekly / Monthly meters are **account-wide** — the same percents the OpenCode dashboard
shows, including usage from other machines. If you only use the Zen pay-as-you-go gateway (no Go
subscription), those three rows read "No data" (turn them off in **Customize**) and the spend tiles still
work.

## Where credentials come from

Use OpenCode as usual. HopUsage reads the `opencode-go` API key from OpenCode's local data directory
(`~/.local/share/opencode`, or `$OPENCODE_DATA_DIR` / `$XDG_DATA_HOME` if you've set them) and sends it
as a Bearer token to the usage API. OpenCode 2 keeps that key in its local databases; OpenCode 1 keeps
it in `auth.json`. Once OpenCode 2 has moved your logins into its databases, HopUsage ignores that
file. OpenCode 1 keeps using `auth.json`, even though recent 1.x versions already create the empty
database table. Logging out of Go in OpenCode 2 is respected. There's no login prompt and no token
to paste. Spend tiles still read the local SQLite logs in that same directory.

When OpenCode uses its built-in ChatGPT Pro/Plus OAuth login, that usage belongs to the Codex
subscription and appears in HopUsage's **Codex** spend tiles and trend, including OpenCode 2's
local logs. It is not mixed into the OpenCode-hosted Go + Zen totals. Its separate per-request token
buckets are estimated with the same cache, long-context, and fast/priority rules as native Codex
usage. Each release channel (stable `opencode.db`, preview `opencode-next.db`) is judged by its own
login, so one channel on an API key never hides another channel's ChatGPT usage. Ordinary OpenAI
API-key traffic is not attributed to Codex.

## The meters and spend tiles

Go meters are percents from `GET https://opencode.ai/zen/go/v1/usage` — OpenCode's own accounting, not
an estimate. Each spend tile shows cost and tokens together (`$4.08 · 1.2M tokens`), the same as Claude /
Codex / Grok Build. Those dollars come straight from the per-message cost OpenCode records for its hosted
gateways on this Mac, so they can be lower than account-wide Go usage. A period with no recorded local
usage reads "No data" rather than a misleading `$0.00`. No log data leaves your Mac.

While the rolling 5-hour session window has no usage in it, the Session row shows no reset time
(fork). Once the window is
running the row shows its reset time — including when OpenCode's whole-percent numbers
still read 0% because less than 1% has been used.

## API Balance

Fork: with an OpenCode API key, the card can also show one **API Balance** row: what the whole
workspace has spent over the last 30 days (including usage from other machines and people), then the
Zen balance left, e.g. "$0.04 · $5.00 left". Hover it for each model. Only Zen pay-as-you-go usage
counts: OpenCode's usage export leaves out Go plan requests, which show in the Session, Weekly, and
Monthly meters instead. The row stays off until you turn it on in **Customize → OpenCode**; once on,
it's always visible.

- **Key:** the default "Models only" key can't read billing or usage. Create a key at opencode.ai with
  **Read only**, **Full access**, or custom **Billing: Read** and **Usage: Read**, and add it in
  **Customize → OpenCode → OpenCode API Key**. It's saved at
  `~/.config/hopusage/opencode-console/opencode.json`. Without a key the row reads "No data". The spend
  needs an owner or admin key; a member's key shows only the balance left.
- **Balance left:** read on every refresh from `GET https://opencode.ai/console/api/billing/status`,
  with the workspace from `GET https://opencode.ai/console/api/v2/me`. This endpoint is the Console's
  own, not part of OpenCode's public API, so it may change without notice; if it does, the row keeps
  its last value and the card shows a warning.
- **Spend:** dollars over the last 30 days, hover for each model's dollars and tokens (the top five by
  name, the rest as Other). It comes from the public `GET https://opencode.ai/console/api/v2/usage/export`
  (`range=30d`, as CSV). **Customize → OpenCode → API Usage → Refresh Every** sets how often it's
  fetched (2 hours by default); a failed fetch tries again after 15 minutes. There's no period start
  day, unlike Codex and Claude.
- **Errors:** a rejected key, a missing permission, or a failed request shows a warning on the OpenCode
  card, with the reason in the log; the Go meters and local tiles keep working. When there's nothing
  else to show, the card shows that reason as its error. A missing permission is checked again on the
  next refresh, so a key whose permissions you change in the Console starts working without a restart.
  An incomplete quoted field invalidates the export. The card keeps the last successful spend for
  the same key and retries after 15 minutes. An unreadable local database doesn't hide API Balance.

## Troubleshooting

- **Session / Weekly / Monthly show "No data"** — those are Go-plan windows. They fill in when you're
  logged into OpenCode Go and the key has an active subscription.
  Zen-only users have just the spend tiles.
- **"OpenCode Go key was rejected"** — the local key was not accepted. Log into OpenCode Go again. If
  you have local usage, the spend tiles still show; only the Go meters read "No data". The same applies
  when the usage API can't be reached.
- **"No OpenCode Go subscription on this key"** — the key is valid but this account isn't on Go. The
  spend tiles still work if you use Zen locally.
- **"Couldn't read OpenCode's auth.json"** — the file, or the login table in
  OpenCode's local database, exists but can't be read. Check
  its permissions, or log into OpenCode Go again to rewrite it.
- **Spend tiles show "No data"** — HopUsage needs OpenCode's local database at
  `~/.local/share/opencode/opencode*.db`. Run an OpenCode session, then refresh.
- **"Couldn't read OpenCode's local database"** — the database (or data directory) exists but couldn't be
  read this refresh. If you're on Go, the percent meters still refresh; quit OpenCode and refresh to
  restore the tiles. If it persists, check the permissions on `~/.local/share/opencode`.

## Under the hood

Go windows: `GET https://opencode.ai/zen/go/v1/usage` with the `opencode-go` key as `Authorization:
Bearer …`. The response is `{ usage: { rolling, weekly, monthly } }`, each with `percent` and
`resetsAt`. A 401 is a rejected key; a 403 `EntitlementError` means no Go subscription.

Spend tiles and trend: assistant-message `cost` and token fields from every `opencode*.db` in the data
directory (OpenCode partitions its database by release channel — stable is `opencode.db`, the preview
line is `opencode-next.db` — so all channels are unioned). Both `opencode-go` (Go) and `opencode` (Zen)
count. OpenCode 1 logs to the `message` table and OpenCode 2 to `session_message`; both are read, and
completed context compactions count too. OpenCode 2 copies old messages into the new table under the
same ID, so each message is counted once. Read-only.
