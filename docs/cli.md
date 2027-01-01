# Command-Line Interface

HopUsage ships a one-shot `hopusage` command for agents and scripts. It prints the documented
[`/v1/limits`](local-http-api.md#get-v1limits) JSON and exits; it never launches or leaves the menu-bar
app running. The output contains stable scalar limits and balances, not UI rows, colors, subtitles,
charts, or spend-history tiles.

```sh
hopusage                 # every enabled provider, refreshing stale cache entries
hopusage codex           # one provider, refreshing when its cache is stale
hopusage codex --force   # refresh through the shared provider engine, cache, print, exit
```

The command and app import the same providers, authentication stores, pricing, refresh coordinator, and
snapshot cache. A normal read reuses snapshots less than five minutes old and refreshes missing or stale
ones. `--force` is the CLI equivalent of the app's manual refresh: it bypasses that freshness gate and
writes successful results to the same cache. Credentials are used locally and never appear in the output.

A cached read of a provider outside the Claude and Codex families skips login shell capture.
Claude and Codex prepare the shell before identifying the requested accounts. When multiple
cards need data, their refreshes overlap. Output still follows the saved card order.

A provider argument names providers by plain string matching, exactly like the
[local HTTP API](local-http-api.md): an exact provider ID names that provider, and a family ID
(`claude`, `codex`) names every account card of that family — with one account that's exactly the one
card, so existing usage keeps working unchanged as multi-account support arrives. The output envelope
contains every matched provider; an ID that names nothing exits with an error. There is no aliasing
or account-picking logic.

A provider argument also limits which sign-ins are read: `hopusage cursor` never opens a Claude or Codex
login, so it can't trigger their Keychain access dialogs, and an unknown ID fails without reading any.
Settings that shape a refresh, such as Codex's Fallback Model and API Usage period start, come from the
app's settings, not from the command's own.

## Install on `PATH`

In HopUsage, open **Settings → Command Line** and click **Install…**. After the standard macOS
administrator prompt, `hopusage` is available globally in new terminal sessions. The installed symlink
points to the signed helper inside HopUsage, so in-place app updates also update the command.

Exit codes are `0` for success, `2` for invalid arguments or an unknown provider, and `4` when a
refresh or local read fails.
