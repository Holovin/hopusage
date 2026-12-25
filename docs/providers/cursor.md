# Grok Build

Grok Build is the app Cursor became on November 30, 2026.

Tracks your Grok Build plan usage using the login from the Grok Build app.

## What it tracks

| Metric | Meaning |
|---|---|
| Total Usage | Plan usage for the billing cycle (percent or dollars; included request count vs. cap on request-based Enterprise accounts) |
| Build Models | Usage percent for Grok Build's own models, including Cursor Grok and Composer |
| Other Models | Usage percent for other models |
| Grok Bot | Grok Bot weekly usage percent and reset time; enabled by default |
| Extra Usage | On-demand spend; user-scoped when available, otherwise the team aggregate; shown as a meter when Grok Build returns a limit. Titled Team Spend when the row shows the team's shared pool. Spend is read from the same budget as the limit: a personal cap shows your own spend, the team pool shows the team's |
| Requests | Optional copy of the included request count vs. cap for custom layouts |
| Credits | Credit balance left from grants and prepaid account balance; off by default |

Teams seats with two usable model-pool percentages use those percentages instead of the legacy
included-dollar cap. Total Usage uses Grok Build's structured total percentage when supplied; it is
unavailable when Grok Build supplies only the two pools. Older team accounts without usable pool data
keep their dollar meter, including accounts that return zero placeholders beside positive spend.
Without a dollar limit or usable model pools, Team/Enterprise accounts use the reported total percentage.

When Grok Build reports your plan name, HopUsage shows it in the card's header.
Enterprise/team seats sometimes still return `GetPlanInfo.planName = Pro`; HopUsage prefers the
billing membership from Grok Build's local state (`stripeMembershipType`) or `usage-summary` when that
membership is `enterprise` / `team` and GetPlanInfo is missing or still says Pro.

Enterprise/team seats that already return usable model-pool percentages from the primary usage API
may still omit on-demand there. In that case HopUsage merges Extra Usage from `usage-summary`
without replacing the live pool meters. Personal Pro seats are not probed for that merge.

Grok Bot has its own usage allowance, separate from Grok Build's normal billing-cycle meter. Its widget
is enabled by default in Grok Build's On Demand section. It uses your existing Grok Build login, so signing
into the Grok CLI is not required.

## Where credentials come from

Just be signed into the Grok Build app. HopUsage reads Grok Build's local state database (and its keychain entries) for the session tokens; refreshed tokens are persisted back. Nothing extra to install or configure.

## Spend history

Today, Yesterday, Last 30 Days, and Usage Trend come from Grok Build's usage history—the same data shown on Grok Build's Usage page. HopUsage keeps each day on your Mac, separately for each Grok Build account, and re-checks today and yesterday on every refresh. Each refresh spends up to 20 seconds filling in missing older days. A failed or short download never erases stored days. A day whose download had unreadable rows is kept as incomplete: it fills a day that has nothing yet, never replaces a complete one, and is fetched again later. While any such day is shown, the card notes that spend totals may be low. After an update from an older version, every stored day is downloaded once more, because older versions could store an incomplete day as complete. On a first run, the spend rows and the chart appear once all 30 days are stored; heavy accounts may take a couple of refreshes the first time.

## Troubleshooting

- **"Not logged in" / token errors** — open Grok Build and make sure you're signed in, then refresh.
- **Some metrics missing** — Grok Build omits fields depending on plan type; missing metrics simply show "No data".
- **Optional lookup failed** — Grok Bot, plan, credit-grant, prepaid-balance, and request-fallback failures stay nonfatal when primary usage is available. HopUsage records fixed, credential-free reasons in the diagnostic log.

## Under the hood

Connect RPC on `api2.cursor.sh` (dashboard usage and `DashboardService/GetSandUsageStatus` for Grok Bot), combined REST fallback at `cursor.com/api/usage` and `cursor.com/api/usage-summary` for Enterprise/team accounts, Stripe balance at `cursor.com/api/auth/stripe`, and paged usage events at `cursor.com/api/dashboard/get-filtered-usage-events`. The fallback combines the included request allowance with structured percentages and user-scoped on-demand spend; neither REST response is treated as the whole account snapshot by itself. The primary dashboard usage request refreshes the token and retries once after a 401/403; optional endpoint failures stay nonfatal when the other fallback response is usable and are recorded in the diagnostic log. Per-day spend imputation uses usage-event token counts priced through the shared [model pricing](../pricing.md); Cursor-native models (`auto`, `composer-*`, …) come from its supplement layer, which maintainers sync from [Cursor models & pricing](https://cursor.com/docs/models-and-pricing.md).
