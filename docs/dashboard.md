# Dashboard

The popover that opens from the menu bar icon. Providers are sections; each section shows the metrics you've enabled.

## First launch

A fresh install opens a welcome screen instead of turning providers on by itself. It lists the providers signed in on your Mac, found without any permission dialogs, and you choose which ones to connect. After you connect providers, a one-time card at the top of the dashboard points to **Customize**, where you can turn any provider on or off; the card stays until you close it with its ✕ button.

When no provider is on, the dashboard shows **Choose Providers**, which opens Customize.

Updates never change the providers you already have on or off — but when an update ships a provider you've never seen, a local check runs once for just that provider and turns it on only if you actually have the tool. See [Which Providers Are On](provider-enablement.md) for the full lifecycle.

Each provider card opens with a header line inside the card — the provider's name, then its plan and mark at the right edge — then its **Always Visible** metrics. When a card is collapsed, On Demand metrics and quick links are hidden. Fork: click any empty spot of the card to expand it — the On Demand rows and quick links follow the Always Visible ones — and again to collapse. A caret in the middle of the card's header shows while the pointer is over the card (beside an early-reset note it moves to the free space before the plan). Open cards stay open across popover closes and app restarts. A provider with neither On Demand metrics nor quick links shows no caret.

Fork: when a provider resets a limit before its scheduled time, its header also reads `• Reset was 14:20` beside the name until you've seen it and started using the limit again. See [Early Resets](#early-resets).

When you expand a card, the tucked-away metrics follow the Always Visible ones directly, with no divider, as a single-column list, so each detail row keeps the full card width.

> **Fork note:** the quick-link buttons are switched off in this fork (`ProviderLink.showsOnCards`), so a
> card shows metrics only. The next paragraph describes the original behavior.

A provider card can also show **quick-link buttons** pinned at the bottom of its expanded section — Status, Console, Dashboard, and the like — that open the provider's own pages in your default browser. They're part of the expander, so collapsing the caret hides them along with the tucked-away metrics. Buttons lay out up to three across, wrapping to a second row when there are more.

## Total Spend

With **Show Total Spend** on in [Settings](settings.md) (off by default in this fork) and at least one enabled provider that tracks daily spend (Claude, Codex, Antigravity, OpenCode, Copilot, Grok Build, or Grok), a card sits above the provider sections. The title is a pull-down menu for **Cost**, **Cost/MTok**, or **Tokens** (Cost is the default; the choice sticks across restarts). A capsule switcher flips the period between **Today**, **Yesterday**, and **30 Days**. The ring, center total, and ranked legend follow the selected metric:

- **Cost** — each segment is that provider's share of combined dollars (biggest spender first).
- **Cost/MTok** — each segment is sized by that provider's dollars-per-million-tokens rate; the center is the blended rate across providers that have both spend and tokens; the legend lists each provider's own rate.
- **Tokens** — each segment is that provider's share of combined tokens.

The ring center is always two short lines — a compact number on top and a quiet unit underneath (`$533` / `dollars`, `12.4` / `million`, or `$1.37` / `MTok`) — so Cost/MTok and big totals stay readable in the hole. Cost modes keep the `$` on the number. Hover the center for the exact one-line figure (and a note when any contributor's dollars are a local estimate — Cost and Cost/MTok only). Each provider keeps a fixed color drawn from its brand (Claude's terracotta, OpenAI's green, and so on), and even a tiny share keeps a visible sliver of the ring. Providers with nothing for the selected metric simply don't appear — they're never counted as zero. (An enabled provider counts even if you've hidden its own spend rows in Customize; other dollar rows, like OpenRouter's API spend, never mix in.) The header's share icon (or right-clicking the card) copies a branded PNG of the ring to your clipboard, just like sharing a provider card. The header also carries a small ⓘ naming the providers that feed the total. A period with nothing to show for the active metric shows a quiet empty state instead of hiding the card.

## Rows

**Metrics with a limit** (session, weekly, credits with a cap) show a progress bar with:

- Fork: the bar has no title line above it; hover the bar to see which metric it is. Its headline names the metric instead of the Used/Left word — `12% session`, `40% weekly`, `7% Fable` — in both modes; hovering it still shows the opposite reading (`88% left`).
- Fork: Claude's Weekly row also holds the Fable limit when the plan has one: both bars, then one line `40% weekly, 7% Fable` with the weekly reset time on the right. Hovering either bar shows one tooltip for both. Fable's bar always keeps one quiet blue; only the Weekly bar changes color.

- A fill whose color is a verdict on the whole window, based on your current burn rate: blue while you're on course to finish with at least 10% to spare, yellow when you're projected to land inside the last 10% with a little cushion to spare, red when you're projected to run out before the reset — or to finish right at the limit with nothing to spare. So a half-full bar burning too fast is already red, and a nearly-drained bar coasting to the reset stays blue. Bars without a reset window (like a credit balance), and fresh windows too young to project, color by the level itself instead: yellow once 80% is used, red once 10% or less is left. The colors come from the system palette, so they adapt to light/dark and accessibility settings, and they never flip with the Used/Left toggle.
- A headline like `48% session` (the value in your Used or Left reading, then the metric name). **Click it** to flip between Used and Left everywhere — hovering shows the opposite reading.
- A reset label like `in 3h 25m` or `today 6:38 PM`. An exact time under 7 days away names the weekday, like `Wed 9:00 PM`; later ones show the date, like `9 Dec 9:00 PM`. A countdown a month or more away reads in months and days, like `in 3m 12d`. **Click it** to flip between countdown and exact time everywhere — hovering shows the other format.
- Fork: no reset time shows while a limit's window hasn't begun, because the time would move with every refresh: Codex's Session and Weekly at 0%, and a session not yet started on Claude, Antigravity, or OpenCode. A reset with a fixed date, like Antigravity's Weekly, stays at 0% too.
- A blue bar also shows an even-pace tick by default (**Always Show Pacing** in Settings, on in this fork; turn it off to keep the tick to yellow and red bars); its projection (`~35% left at reset`) shows only when you hover the bar. A metric with nothing used yet stays plain either way — there's no pace to project until something has been spent.
- A yellow bar adds the even-pace tick on the bar (where usage would sit if you burned evenly across the window). Its cushion is always at least 1%; if you're projected to finish with nothing to spare it turns red instead.
- A red bar still shows the even-pace tick. Hover it for the projected run-out time — `Limit in 3h 5m` or `Limit today 11:49 PM`, following the same countdown/exact format as the reset label. When you're projected to finish right at the limit, no time shows.
- Once the balance is spent — actually empty, or so close it rounds to `0` (like `0% left` or `$0.00`) — the bar stays red (hover it for `Limit reached`), no matter how gentle the burn rate looked. A visibly empty bar never shows a calmer color.
- **Hover the bar** for the metric and its usage so far on the first line (`Session: 12% used`) and the pace projection at reset after it (a red bar adds the run-out time in between): a blue bar shows the cushion you're on course to finish with (`~35% left at reset`), a yellow bar the usage you're on course to finish with (`~92% used at reset`), a red bar how far past the limit you're projected to land (`~12% over limit at reset`, or `~100% used at reset` when you're projected to finish right at it). Once spent it reads `Limit reached`.

**Metrics without a limit** (daily spend, balances) show as a single line like `$4.08 spent` or `1.2M tokens`. The Today / Yesterday / Last 30 Days rows combine cost and tokens (`$4.08 · 1.2M tokens`); Last 30 Days covers 30 calendar days, today included; it, its model breakdown, and its unknown-model warning count only days in that window, also when an older history is reused after a scan miss. Each row can be turned on or off in Customize. A day with no usage reads "No data" rather than a misleading `$0.00 · 0 tokens` — the same as when the source can't be loaded at all. Big numbers are abbreviated to keep rows tidy (`$2.06K`, `1.5B`) — hover the value to see the exact figures and source note, such as a local estimate.

Fork: some rows step aside at zero, even while they are on in Customize: **Rate Limit Resets** on Claude and Codex, and Codex's **Extra Usage**. They come back as soon as there is something to show.

For Claude, Codex, Antigravity, OpenCode, Copilot, Grok Build, and Grok spend rows, the value gently highlights when you point at it, signaling it's interactive; hovering it for a moment opens a small model breakdown for that period: a ranked list of models, each showing its name and spend on one line, its share percentage and tokens on the next, and a thin share bar. Grok Build groups its per-thinking-effort model names (like `claude-opus-4-8-thinking-max`) under the base model. Long tails fold into **Other** — anything past the top named models or under 5% of the period. Models no pricing source can price don't appear here (or in the row's totals) at all; the row's warning triangle names them instead (see [Pricing](pricing.md)).

**Usage Trend** (Claude, Codex, Antigravity, OpenCode, Copilot, Grok Build, and Grok) is a small bar chart of the last 30 days of token usage, today included — one bar per day, drawn from the same source as that provider's spend rows (Grok Build's usage history for Grok Build, local data on this Mac for the rest). **Hover it** for the peak day, the date range, and the source. It's on by default; turn it off or reorder it from Customize like any other metric. It can't be starred for the menu bar — the strip shows single values, not a chart. With no usage in the last 30 days it reads "No data", even when older history exists.

With [iCloud Sync](icloud-sync.md) on, the machine-local providers' spend rows, trends, warnings, and
model breakdowns are rebuilt from all synced Macs. Grok Build stays unchanged because its usage history is
already account-wide. Quotas, plans, balances, and provider errors always describe this Mac's refresh.

Rows with a reset date tick every 30 seconds, so countdowns and pace stay live between refreshes.

## Early Resets

Fork: when a provider resets a percent limit before its scheduled time, the card's header says so beside
the name: `• Reset was 14:20` (`Wed 14:20` on a later day, `15 Feb 14:20` after a week).

- The note stays until you have had it on screen in the popover, however many background refreshes
  or app restarts pass. After that it goes away once a limit that was reset is above 0% again; while
  it reads 0%, the note stays.
- It counts as a reset when usage drops by more than 1 point over 5 minutes before the scheduled
  reset — the same rule as the Server Resets alert, whose toggle doesn't affect the note. Using a reset
  credit or upgrading the plan looks the same to HopUsage and shows the note too.
- Only limits turned on in Customize count.
- Switching accounts doesn't show it on Claude, Codex, and Grok Build. HopUsage can't tell accounts
  apart on the other cards, so there a switch to an account with less usage can look like a reset.
- The time is when HopUsage noticed the reset, or the start of the new window when the provider reports
  one that began since the previous refresh.

## Right-click menus

Every row: **Hide · Star for menu bar / Unstar · Refresh \<provider\> · Customize…** (Customize opens straight to that provider's metrics.) Below them, the same items as the footer's **Options** menu: **Settings · Share Screenshot ▸ · About HopUsage · Quit HopUsage**.
Provider headers: **Hide \<provider\> · Refresh \<provider\> · Customize…** (Hide turns the whole provider off; turn it back on in Customize. Customize opens straight to that provider's metrics.). Below them, the same Options items as the rows: **Settings · Share Screenshot ▸ · About HopUsage · Quit HopUsage**.

## Share

Copy a clean, branded PNG of one provider's usage, or of all of them at once, to your clipboard, ready to paste into a chat, a tweet, or a doc. There are two ways to reach it:

- Right-click a provider header or any metric row and choose **Share Screenshot** ▸ *\<provider\>*, or **All** (fork) for every provider card on the dashboard in one tall image.
- Hover a card's header and click the copy button that takes the place of the provider's mark.

The image is a flexible-height PNG that matches the provider's card on the dashboard — the same header line (name, plan, and mark) and the metric rows you currently see for that provider, so an open card shows its On Demand rows and a collapsed one doesn't. **All** keeps the dashboard's order and each card's open or collapsed state; the Total Spend card isn't included, and a very tall image is saved at a lower resolution. Fork: there is no HopUsage mark or tagline on it. It follows your Light/Dark appearance and shows everything on the card as-is (nothing is hidden or blurred).

## Footer

> **Fork note:** the footer is one line: **Updated 3m ago** on the left (click it or press **⌘R** to
> refresh; hover for the countdown to the next update) and the app version on the right. The Options
> button is switched off (`PopoverFooter.showsOptionsButton`); its items — Settings, Share Screenshot,
> About, Quit — are in every metric row's right-click menu, without **Check for Updates…** (the updater
> is switched off) or **Report an Issue…**. The paragraph below describes the original footer.

The bar pinned to the bottom of the popover. On the left: the app version, and a live "Next update in …" countdown you can click (or press **⌘R**) to refresh right away. On the right: an **Options** menu button. It holds everything in one place — **Customize**, **Settings**, **Share Screenshot** (submenu of providers), **Check for Updates…**, **Report an Issue…**, **About HopUsage**, and **Quit HopUsage**. **Report an Issue…** opens GitHub's issue chooser in your browser.

## Customize

Press **Return** to open Customize, choose **Customize…** in a metric row's right-click menu, or use the **Customize** row at the bottom of Settings. It's a two-level screen: a list of providers, then a provider's detail.

Fork: the default provider order is Claude, Codex, Antigravity, OpenCode, Copilot, Grok Build, then the rest alphabetically. The **provider list** shows every provider with a switch to turn it on or off, a count of its metrics, and a chevron into its detail. Turn a provider off and it stays in the list, greyed — its metrics hide from the dashboard and menu bar but keep their setup for when you turn it back on. Drag enabled providers by their grip to reorder; tap a row to open its detail. On a fresh install only the providers you connect on the welcome screen start on (see "First launch" above); this list is where you add the rest.

A provider's **detail** has a back button and provider-specific Reset control in its top bar, followed by two metric sections: **Always Visible** (shown on the dashboard card) and **On Demand** (tucked behind the card's caret). Each metric row has a drag grip, its name, an always-visible star for the menu bar, and an on/off switch. Drag a metric into the other card—or onto one of that card's rows—to move it between Always Visible and On Demand. An empty card shows a dashed **Drag metrics here** target. You can star up to two metrics per provider. OpenRouter and Z.ai also show an **API Key** section here, where you can add, replace, reveal, or clear that provider's key. Fork: Claude (**Anthropic Admin Key**), Codex (**OpenAI Admin Key**), and OpenCode (**OpenCode API Key**) have the same section for their API spend row, plus an **API Usage** section for how often it refreshes and, on Claude and Codex, the day its period starts.

> **Fork note:** dragging a metric row on the dashboard is switched off; reorder rows here in
> Customize. Dragging a provider header still reorders sections. The paragraph below describes the
> original behavior.

Drag-reorder also works directly on the dashboard — drag a row within its provider, drag it across the caret boundary while the card is open, or drag a provider header to reorder sections. On a Force Touch trackpad you'll feel a light tap each time the dragged item snaps into a new slot.

The default reset layout keeps most providers' core quota meters and Usage Trend always visible, then tucks balances, reset details, and spend-history rows on demand. Exceptions: every OpenCode row, Claude's and Gh Copilot's Extra Usage, OpenRouter's Balance, and Copilot's Today, Yesterday, and This Period stay always visible, while Antigravity's Other pair, Grok Build's Grok Bot, Z.ai's Web Searches, and OpenRouter's Key Limit start on demand. Optional detail rows like Grok Build Requests/Credits stay off by default, but start on demand if you enable them.

If a card is missing for a while (signed out, or an account not found at launch), its Customize choices are kept: editing other cards meanwhile doesn't reset its enabled, starred, or on-demand metrics, and it returns as you left it. **Reset All Customization** resets missing cards too.

Made a change you didn't mean to? Press **⌘Z** to undo — it works anywhere in the popover (the dashboard and Customize alike) and steps back through your recent customization changes one at a time: hiding or showing a metric, reordering metrics or whole providers, starring or unstarring, and moving a metric across the divider all undo. Each step restores the exact previous arrangement. Undo is per-session (it starts fresh after a relaunch), and resetting clears it.

When HopUsage ships a new default metric, existing layouts get it once. If you turn it off, it stays off. Fork: a metric added in an update takes its place in the provider's order (right after the metric before it), not the end of the list. A provider's **Reset** button (top right of its detail) restores that provider's default metrics, order, menu-bar stars, and which metrics start on demand, but leaves other providers and the provider order untouched. The **Reset All Customization** button (top right of the provider list) does the same for every provider at once, restores the default provider order, and re-detects your installed tools — turning providers back on for exactly the tools set up on your Mac, using the same local check as the welcome screen (see [Which Providers Are On](provider-enablement.md)). It asks for confirmation first, since it wipes the whole layout and re-detects providers, and can't be undone.

## Keyboard

| Key | Action |
|---|---|
| Return | From the dashboard, open Customize; from a provider detail, return to the provider list; from the provider list or Settings, return to the dashboard |
| Esc | From a provider detail, return to the provider list; from the provider list or Settings, return to the dashboard; from the dashboard, close the popover |
| ⌘Z | Undo the last customization change (app-wide; repeat to step back) |
| ⌘R | Refresh now from the dashboard or Settings (skips the cache) |
| ⌘, | Open / close Settings (in the popover) |

⌘Z and ⌘, follow your keyboard layout: they match the character you type, not the key's position.

A global shortcut (recorded in Settings) toggles the popover from anywhere.

## Closing

Closing the popover resets navigation state: scroll position returns to the top and Customize / Settings close. Provider cards remember whether their expand caret was open.
