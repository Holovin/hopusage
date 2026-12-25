# OpenRouter

Tracks your [OpenRouter](https://openrouter.ai) credit balance and spend from your account API key.

## What it tracks

| Metric | Meaning |
|---|---|
| Credits | Lifetime spend against the credits you've purchased (a dollar meter) |
| Balance | Prepaid credits remaining |
| Today | Spend so far today |
| This Week | Spend so far this week |
| This Month | Spend so far this month |
| Key Limit | Spend in the current limit window against this key's cap — reads "No data" when the key has none configured |

HopUsage shows the reported tier (such as "Pay as you go" or "Free tier") in the card's header.

## Where credentials come from

Like Z.ai, OpenRouter has no companion app or CLI that leaves a credential on your
machine, so you supply an API key. Create one at [openrouter.ai/keys](https://openrouter.ai/keys),
then add it in **Customize → OpenRouter → API Key** (recommended): click Add, paste the key, and Save.
The key is stored at `~/.config/hopusage/openrouter.json` and picked up on the next refresh.

You can also provide the key directly (checked in this order, first match wins):

1. **Config file:** `~/.config/hopusage/openrouter.json` — the file Customize writes:

   ```json
   { "apiKey": "sk-or-v1-..." }
   ```

   A plain-text file containing just the key, or `~/.config/openrouter/key.json`, also work.

2. **Environment variable:** set `OPENROUTER_API_KEY` (or `OPENROUTER_KEY`) in your shell profile (e.g. `~/.zshrc` or
   `~/.zprofile`). On launch the app reads your login shell's environment, so a key exported there is
   picked up even when the app is started from Finder or the Dock — not just when run from a terminal.
   When a key is found here, the API Key section shows it as read-only ("From Your Environment")
   with an **Override With a Custom Key** checkbox.

A key saved through the app overrides an environment key (the config file is checked first); removing
the saved key falls back to the environment key, or to none.

## Troubleshooting

- **"No OpenRouter API key"** — add the key in Customize → OpenRouter (or the config file / env var), then refresh.
- **"API key invalid"** — both endpoints rejected the key (401/403). Check or recreate it at openrouter.ai/keys.

## Under the hood

Two REST calls with a `Bearer` token against `https://openrouter.ai/api/v1`:

- `GET /credits` — account-wide `total_credits` and `total_usage`; the Credits meter and Balance come
  from these.
- `GET /key` — the tier, daily/weekly/monthly spend, and an optional per-key cap
  (`limit` minus `limit_remaining` for the current window).

Either call alone is enough; rows from the one that failed read "No data".

A period spend of `$0.00` is shown as a real, measured zero (the API reports it directly) rather than
"No data". Credit values may be up to ~60 seconds stale on OpenRouter's side.
