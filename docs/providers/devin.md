# Devin

Tracks your Devin quota using the login from the Devin CLI or the Devin app.

## What it tracks

| Metric | Meaning |
|---|---|
| Weekly | Weekly quota used (falls back to the daily figure when Devin hides the daily quota and reports neither a weekly percentage nor a weekly reset) |
| Daily | Daily quota used (reads "No data" when Devin hides the daily quota) |
| Extra Balance | Overage/extra-usage balance in dollars |

If Devin supplies a weekly reset but omits the weekly percentage, the weekly quota is exhausted (100% used).

When Devin reports your plan name, HopUsage shows it in the card's header; otherwise the header reads Unknown.

## Where credentials come from

Checked in this order — whichever works first wins:

1. Devin CLI credentials: `~/.local/share/devin/credentials.toml` (uses `windsurf_api_key`, and `api_server_url` when present)
2. The Devin app's local state database

If the request with the CLI credentials fails for any reason and the app has a different key or API server, the app's auth is used instead.

## Troubleshooting

- **"Run devin auth login or sign in to Devin…"** — no working login was found. Run `devin auth login`, or sign into the Devin app, then refresh.
- **Weekly shows the daily figure** — when Devin hides the daily quota and reports neither a weekly percentage nor a weekly reset, the daily quota is shown in the Weekly row so it stays meaningful.

## Under the hood

Connect RPC `GetUserStatus` on the configured API server (default `server.codeium.com`). Quota percentages arrive as "remaining" and are flipped to "used". No token refresh — a 401/403, like any other failed request, switches to the next auth source instead.
