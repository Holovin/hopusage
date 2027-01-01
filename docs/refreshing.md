# Refreshing & Caching

## When data updates

- All enabled providers refresh together: once at launch, then every 5 minutes (a fixed cadence — there's no setting for it). Opening the popover does not start a second automatic pass. Providers fetch in parallel, so fast cards update without waiting for a slow one; close-together results are briefly grouped so a burst shows as one update and is saved once (adapted from Runway (mstallone/runway) #47, MIT). The batch itself still finishes only after every provider returns; notifications, history sync, and the next five-minute wait begin after that point.
- Turning a provider on (yourself in Customize, or automatically by first-launch/new-provider detection) fetches it promptly instead of waiting out the interval — even when the change lands in the middle of a refresh that's already running.
- The Dashboard and Settings footer shows `Updated Nm ago` (fork; hover it for `Next update in Nm`, the countdown to the next scheduled pass). **Clicking it (or pressing ⌘R while that footer is present)** refreshes immediately, skipping the cache; it doesn't move the scheduled pass, so the countdown in the tooltip keeps pointing at it.
- Saving or removing an API key, or changing a Codex or Claude card's API Usage period start, fetches right away. Changing the Codex Fallback Model does the same for every Codex card. A fetch already running for the old key, period, or model is discarded, and several quick changes share one follow-up fetch for the latest value.
- An explicit CLI request includes matching cards even when disabled. A full read includes the enabled cards. Both use the catalog's descriptions for fresh results and create a provider only for a fetch. The CLI drains only log caches that queued writes for this read.
- The one-shot `hopusage` command reuses this same persisted cache for five minutes, refreshes missing or stale entries without starting the app, and exits. `hopusage --force` runs the same forced provider refresh as ⌘R regardless of cache age.
- While a provider is fetching, a small spinner appears next to its name (and one shows in the footer beside **Updating…**), so you can tell a refresh is in flight rather than wondering if the numbers are stale.
- With [iCloud Sync](icloud-sync.md) on, a refresh batch writes one machine-history file after the whole
  batch finishes. Manual provider refreshes write after that provider finishes, and adjacent changes are
  debounced into one write.

## Caching

Snapshots are cached on disk and load instantly at launch, so you see your last-known values immediately instead of placeholders — even before the first fetch finishes.

Claude and Codex cache entries also remember which account produced them. Even the single Codex
card checks both workspace and email when available. With no email it can check only the workspace. If you swap the account
signed in at the provider's default home between launches, the previous account's cached values are
discarded at the next launch (the card starts empty and fills on its first fetch) instead of briefly
showing the old account's limits and plan under the new login. The same holds while the app runs: if the
account changes while a fetch is in flight, that result is dropped, and the spend history kept from an
earlier fetch is reused only when the same account produced it. A confirmed switch also hides the
old limits and clears that login's error and retry delay before the new request starts. A result whose account can't be confirmed
is not shown under the current card, and a fetch started before a setting changed (such as a period start
or a Fallback Model) is discarded after the change. The app and CLI check the same per-card settings
revision before using or saving a cached reading. A later timestamp cannot make an old setting win.
The affected card drops its previous reading while it fetches the new one. The CLI checks again
before returning a batch. The revision is a random identifier and contains no credentials.

Claude and Codex share one read of pi sessions for the same folder and time window during a group
refresh. Duplicate messages are removed once. Each provider still calculates its own totals and prices.

During a group refresh, Codex cards share one list of log-folder owners. After the optional API
billing request, each card rechecks the folders that contributed to its history. A confirmed login
change there discards both a newly calculated estimate and any previous total for those folders.

Codex checks the login, history sources and Fallback Model before collecting a delayed result or
carrying a previous estimate into a new reading. An unreadable home can keep its last estimate, also
when its check runs out of time before the Fallback Model's rates are known.
A confirmed ownership change, a new Fallback Model, or a change to its availability or rates requires
a new calculation. The scan uses the same prices for native logs, pi and OpenCode.

The app and the `hopusage` command share this cache. The app updates the in-memory reading immediately.
A background queue takes a file lock, reads the stored cache again and keeps the newer result per
provider (to the millisecond). The dashboard can adopt a newer reading for the same account and
settings. Early reset notices use the result kept after that comparison. The command waits for
pending writes before it exits. If the file lock is busy or a write fails, HopUsage keeps the latest
pending reading in memory for the next save. A busy lock cannot block exit indefinitely.

A cached value only counts as *fresh* (skip-a-refresh fresh) when it was fetched **during the current running session**. So a value cached in an earlier session always re-fetches on the first pass after launch — you still see it instantly, but the app never waits out the old interval before getting live numbers. This matters after an update: a new app version refreshes right away instead of showing the previous version's data until its interval lapses. Within a session, a freshly fetched value then counts as fresh for one refresh interval before the next pass re-fetches it.

Claude, Codex, Grok, Copilot, and pi spend history has a separate local-log parse cache under
`~/Library/Application Support/HopUsage/log-scan-cache/`. It stores parsed usage events before HopUsage
applies model-rate estimates, so pricing updates take effect without re-reading unchanged JSONL. On
relaunch, an entry is reused only when its path, file identity, size, modification and change times,
and parser version still match. Replacing a file while keeping its size and date also invalidates
Claude's cached session owner.
The scanner opens only records for requested paths in the current window. Other cards can load
the rest later. Cards sharing a manifest reuse its index while the file remains unchanged. A replacement
by the app or CLI reloads the index. Claude, Codex, Grok, Copilot CLI and pi can all resume an append-only log.
On growth HopUsage checks the entire previous prefix in bounded chunks and parses only the appended
lines. Unchanged files skip both steps. A changed prefix, truncation, incomplete line, or unusable state
falls back to a full streamed parse instead of dropping that record. Same-home cards share parsed data,
and changing one source file rewrites only that file's record. For logs with at least 512 events, small
appends go into one separate file. Providers read the two event lists in order without first copying
them into a single list. HopUsage combines the two files when added events exceed a quarter
of the base or 4,096 events. A missing or inconsistent part is rebuilt from the log. Old files leave the cache as the history
window advances, and identities unused for 35 days are removed. App writes are debounced until after
refresh; the one-shot CLI drains pending writes before it exits.

If a discovered log cannot be read, HopUsage warns and keeps the last complete history for the same
account and sources for one refresh. If the log is still unreadable on the next refresh, or there is no
complete history, the readable rows are shown with the warning, so new usage keeps counting. A successful
empty scan still clears old usage. Failed files are retried on the next scan.

The append-only scanner is adapted from Runway (mstallone/runway, MIT). The Codex line scan checks
event markers in one pass, also adapted from Runway #45.

## When a fetch fails

A failed refresh **never wipes your data**: the last good values stay on screen, and a small warning triangle appears next to the provider's name — hover it for the error message (e.g. "Not logged in"). The error clears on the next successful refresh.

The two-minute refresh limit includes both account checks and the provider request. Its spinner stops, the
warning triangle reads "Refresh timed out after 120s", and it is tried again on a later pass — so one
stuck provider can't leave a spinner turning for the rest of the session. The wait is deliberately long:
a healthy provider on a slow network can legitimately take over a minute, and it should be reported as
slow, not as broken.

The last good normalized history is preserved too, so a temporary provider failure—or a successful
limit refresh whose local log scan is temporarily unavailable—does not remove this Mac's previous
contribution from an iCloud-combined spend total.

Rows that have never had data show "No data" rather than made-up numbers.

## Keychain access

Some logins live in your macOS Keychain, and macOS asks before HopUsage can read them.

- Choose **Always Allow** so later refreshes stay quiet.
- Each login shows one request at a time, and HopUsage waits for your answer.
- If you choose **Deny**, HopUsage stops asking for that login until you refresh manually.
- A renewed login is saved back only if it still matches what is stored, so a login another tool just changed is left alone. A renewed Keychain login too long to save in one piece (about 2 KB) is not saved at all; the error is logged and the stored login stays as it was.

## Stale data

Because a failed refresh keeps the last good values on screen, those values can persist if refreshes keep failing — so a plan or limit that changed on the provider's side could otherwise keep showing the old figures indefinitely. To make that obvious, a small **"Outdated"** tag appears next to the provider's name once its data is more than a couple of refresh cycles old (about ten minutes); hover it for the precise age ("Last updated 3h ago"). The tag stays short so it never crowds a long plan name. When you see it, the numbers below are from that earlier time, not live — usually because the provider is failing to refresh (check the warning triangle) or the Mac was asleep. A successful refresh clears it.
