# Adding a Provider

How to add a new AI provider to HopUsage. Read the [architecture overview](architecture.md) first so the
pieces below make sense.

## What a provider is

A provider is a small Swift module under `Sources/OpenUsage/Providers/<Name>/` that conforms to
`ProviderRuntime`. It has three parts:

- an **auth store** that reads credentials already on the user's machine (config files, keychain),
- a **usage client** that calls the provider's API,
- a **mapper** that turns the response into the app's metric vocabulary.

HopUsage never asks the user to paste a login token (providers with no local login take an API key; see
[User-supplied API keys](#user-supplied-api-keys)) — if the provider's own CLI or app has already logged in,
HopUsage reads those existing credentials.

Besides `refresh()`, every provider implements `hasLocalCredentials()` — a cheap, local-only check
(files, keychain; never the network) for whether those credentials exist at all. The welcome screen on a
fresh install probes it to preselect the providers the user actually has (see `FirstLaunchSetup`), and existing
installs probe it once on the first launch after your provider ships (see `NewProviderSeeder`) — so
implementing it correctly is what gets the new provider auto-enabled for the users who actually have
the tool (see [Which Providers Are On](provider-enablement.md)). Mirror the same credential sources
`refresh()` reads, and run blocking loads via `loadOffMainActor`.

## The metric contract

`refresh()` returns a `ProviderSnapshot` whose `lines` are `MetricLine` values. Pick the case by the shape
of the number, not by the provider:

- **`.progress`** — a bounded meter with `used`, `limit`, and a `format`:
  - `.percent` for quota-style limits (session, weekly),
  - `.dollars` for a capped dollar amount (credits with a ceiling),
  - `.count(suffix:)` for a capped count (e.g. requests per cycle).
  - Add `resetsAt` when the window resets at a known time, and `periodDurationMs` for the cycle length.
- **`.values`** — an unbounded row carrying one or more raw numbers (each a `MetricValue`: a number, its
  kind, an optional unit label like `"tokens"`). Use it for any limitless numeric row — a spend day carries
  dollars *and* tokens, Codex credits carry dollars *and* a count. The widget picks which to show
  (cost-only, tokens-only, or both) via its descriptor, and formatting happens at the display edge, so the
  menu bar never re-parses a string. Prefer this for numbers.
- **`.badge`** — a short status pill, like `Disabled` or a pay-as-you-go cap. Use it for state rather than
  a fillable number.
- **`.chart`** — dated numeric points for a compact usage-trend row.
- **`.text`** — a string-valued provider notice preserved in the local API. It does not render a widget;
  use `.progress`, `.values`, `.badge`, or `.chart` for every descriptor-backed row.

Set the snapshot's `plan` when the provider exposes a plan name. On failure, return
`ProviderSnapshot.error(provider:error:)` with a typed provider error when possible, so telemetry can group
the failure by a stable, non-private reason such as "not logged in" or "network". Use the message-only
factory only when there is no typed error, and never return stale or empty data silently.

## Steps

1. **Check first.** Look at open issues and `docs/providers/` to see if the provider is already requested
   or in progress.
2. **Create the module.** Add `Sources/OpenUsage/Providers/<Name>/` with the auth store, usage client, and
   mapper. Use `SingleCardProvider` with a static `card` for one card, or `CatalogProvider` for multiple
   account cards. Both extend `ProviderRuntime`. Implement `refresh()` and `hasLocalCredentials()`.
   The probe must stay local-only and reuse the same auth-store
   loaders and credential-usability filters that `refresh()` starts with — don't write a second
   credential-reading path. Reuse the shared helpers in `Support/` (`ProviderParse` for
   JSON/number/percent parsing, `OpenUsageISO8601` for timestamps) instead of copying them.
3. **Declare its widgets.** Implement `static func descriptors(for provider: Provider) -> [WidgetDescriptor]`.
   Keep this independent of runtime services so the CLI can export cached limits without loading them.
   Use the factories in
   `WidgetDescriptor+Factories.swift` (`percent`, `boundedDollars`, `boundedCount`, `values`, `combined`, `spendTiles`, `dollarBalance`,
   `badge`, `usageTrend`). Add the metrics that should start on to `DefaultLayout.metricIDs`, and the ones
   that start On Demand to `expandedMetricIDs`; a metric missing from `metricIDs` starts off.
4. **Register it.** Add the provider to the list in `ProviderCatalog`, which sets the default order for the app
   and the CLI alike. Use `add(ExampleProvider())` for one card, or `add(card) { ... }` for each
   account. Create services inside the factory so a fresh CLI cache hit skips initialization.
5. **Test it.** Add focused tests under `Tests/OpenUsageTests/`, including a mapper test that feeds a
   sample API response and checks the resulting metric lines.
6. **Document it.** Add a page under `docs/providers/` covering what it tracks, where its credentials come
   from, the endpoints it calls, and what its error states mean.
7. **Run it.** Build and launch with `./script/build_and_run.sh` and confirm the provider shows up.

## Conventions

- Validate only at the boundary (the API response); trust the app's internal types.
- Match the metric labels and units the provider's own dashboard uses, so numbers are recognizable.
- Declare the provider's **quick links** on its `Provider` value (`links:`). (Fork: the buttons are switched off with `ProviderLink.showsOnCards`, so they aren't shown; keep declaring them so backports conflict less.) Each link is a `ProviderLink(label:url:)` rendered as a button in the card's expanded area that opens the URL in the default browser. Ship the provider's own Status / Console / Dashboard pages where they exist; leave `links` off (it defaults to empty) for providers without any. Cap at **two** links per provider (usual labels: Status, Dashboard, API Keys, or Usage). Only `http(s)` URLs with a non-empty label render.

## User-supplied API keys

Most providers read credentials already on the machine (a companion CLI/app's session, the keychain).
A provider with nothing local to read — OpenRouter is the first — conforms to `APIKeyManaging` so the
**API Key** section of its Customize page manages its key with no per-provider UI work:

- The auth store exposes a four-state `keyStatus()` (`notSet` / `fromEnvironment` / `saved` /
  `overrideActive`), a `currentAPIKey()` for the reveal toggle, and `saveAPIKey(_:)` / `deleteAPIKey()`
  that write to a config file the auth store already reads. Config-file precedence over the env var is
  what makes a saved key an override for free.
- The provider conforms by delegating those to its auth store. It can also set the empty field's hint
  (`apiKeyPlaceholder`) and the section's title (`apiKeySectionTitle`).
- `AppContainer` collects every `APIKeyManaging` provider into `apiKeyProviders`, and each
  provider's Customize page shows its own entry. Register the provider as usual and the section appears.

Persist the key to a file the auth store already checks (don't introduce a parallel store), so the
file remains the source of truth and a user can still edit it by hand.
