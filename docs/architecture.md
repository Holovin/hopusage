# Architecture

A high-level map of how HopUsage is put together, for people working on the code. For what the app
*does*, start with the [behavior docs](README.md).

## The shape of the app

HopUsage is a SwiftPM package with a shared module and two thin executables — there is no Xcode project.
The main executable is a menu-bar app: a SwiftUI interface hosted inside an AppKit status item and panel.
The code is grouped by role:

- `App/` — startup and the AppKit bridge (status item, panel, the app entry point).
- `Models/` — the small value types the rest of the app speaks in (`MetricLine`, `WidgetData`, descriptors).
- `Providers/` — one folder per provider (Claude, Codex, Cursor, Devin, Grok, OpenCode, …).
- `Stores/` — the mutable state the UI observes.
- `Services/` — shared infrastructure (HTTP, the local API, process running).
- `Pricing/` — the shared engine that turns token counts into estimated dollars.
- `Support/` — small shared helpers (formatting, parsing, animations, drawing the menu-bar strip).
- `Views/` — the SwiftUI screens (dashboard, customize, settings).

## Composition root

`AppContainer` is the one place that wires everything together. At launch it builds the list of
providers, turns it into a `WidgetRegistry`, creates the stores, starts the periodic refresh loop, and
starts the local HTTP API. Everything else receives what it needs from here rather than reaching for
globals, which keeps the pieces testable in isolation.

The `hopusage` executable imports the same module. It reads descriptions from `ProviderCatalog` for the
requested cards. `WidgetDataStore` creates the full provider only when its data is missing, stale or
forced with `--force`. Fresh cache hits still use the same descriptors as the app. A matching launch
snapshot stays available to a newly created provider. Providers annotate the scalar resources they export through the stable
limits contract; the CLI and `/v1/limits` share one serializer over those same normalized snapshots.
It never launches the GUI or duplicates provider, auth, pricing, or mapping logic.

## The provider pipeline

Each provider is a small module that conforms to `ProviderRuntime`. A refresh flows through three parts:

1. **Auth store** — reads credentials that already exist on the machine (config files, keychain). HopUsage
   never asks the user to paste a login token. The exceptions are API and admin keys entered in Customize:
   OpenRouter, Z.ai, and the optional API spend rows on Claude, Codex, and OpenCode.
2. **Usage client** — makes the HTTP calls to the provider's API.
3. **Mapper** — turns the provider's response into the app's own vocabulary: a `ProviderSnapshot`
   containing typed widget values (`.progress`, `.values`, `.badge`, `.chart`) plus `.text` notices that
   remain available through the local API but do not render as widgets.

Because every provider produces the same normalized `MetricLine` shapes, the UI renders them all the same
way and doesn't need to know provider-specific details. To add one, see
[Adding a provider](adding-a-provider.md).

Claude, Codex, Grok, Copilot, and pi share `IncrementalJSONLScanner` for local JSONL history. Its per-file parsed events
are cached by path, size, and modification time in a versioned Application Support store, partitioned by
provider/home identity. Provider instances reading the same home share one scanner actor, which avoids
duplicate parsing across cards. At launch the scanner reads a manifest, then opens records for the
requested paths in the current window. Other cards can load their records later. Scans drop
source-file records as their modification dates leave the requested history window, while aggregation and
pricing still run on every refresh from the cached events. Files are read in small bounded batches;
unusually large individual records are skipped and logged so media-heavy or malformed histories cannot
exhaust memory.

A normal write encodes changed records, merges the manifest under the app/CLI lock and removes
known obsolete records. A sweep on the first write and at most once per day per identity also
removes orphan records. A schema change or damaged manifest starts a new sweep.

## Local processes and SQLite

Credential and discovery helpers capture stdout and stderr on separate private queues. Both streams
are read while the command runs, so large output and a busy shared worker pool cannot strand pipe
reads. A command that reaches its deadline still terminates its process tree and reports a timeout.

Provider database reads use the system SQLite library. A read opens an existing database, checks
that each statement is read-only and respects cancellation. WAL recovery can require a second open
with write access to the sidecar files. Query-only mode remains on. Credential writes retain the
separate command-line path, including the conditional update for a rotated Grok Build login.

OpenCode, its Codex history, and Copilot CLI read usage rows as SQLite returns them. Only a
completed query contributes to the totals. Each scanner retains the keys or latest messages it
needs to match copies across tables, release channels, or session logs.

## Stores

The UI reads from a few observable stores:

- `WidgetDataStore` — the latest snapshot per provider, plus refresh and caching. It keeps machine-local
  cached snapshots separate from rendered snapshots so peer history can never be written back out and
  counted again. Refresh scheduling, history rendering, notifications and metric resolution live in
  separate extensions. The snapshot writer merges updates on a serial queue shared by copies of
  the cache. Both normal completion and app exit drain pending work.
- `LayoutStore` — which metrics are shown, the provider/metric order, and which metrics are starred for the
  menu bar. It indexes placements by descriptor until the layout changes.
- `ProviderEnablementStore` — which providers the user has turned on or off.
- `ICloudUsageSyncStore` — one coordinated, atomic history file per Mac, iCloud metadata notifications,
  and the visible device/error state. File access is injected for lifecycle and failure tests.

Refresh runs on a timer in `AppContainer`; each pass respects the cache, so the network is only hit once a
snapshot has actually expired.

Providers with spend tiles carry an explicit history scope beside their export descriptors. Machine-local
sources can be summed across device files; account-wide sources such as Cursor cannot. `WidgetDataStore`
re-renders only the spend rows from the union, leaving quota and error state local.

## The AppKit bridge

macOS menu-bar apps live in an `NSStatusItem`. HopUsage shows its content in a custom, key-capable
`NSPanel` rather than an `NSPopover`: a popover's window is only key while the whole app is active, and
activating a menu-bar (accessory) app is asynchronous and unreliable on recent macOS, so a popover
ends up unable to receive keystrokes until a second click. A non-activating `NSPanel` whose
`canBecomeKey` is `true` takes key focus the instant it opens, so keyboard navigation and the Settings
shortcut recorder just work. `App/` owns that AppKit layer and hosts the SwiftUI views inside it, so
the bulk of the UI can stay plain SwiftUI.

SwiftUI measures each screen's content and drives panel resizing on the same animation clock as screen
navigation. Row positions used for drag reordering stay outside observable view state, so scrolling and
screen transitions don't rebuild their entire lists, and the panel's shadow updates once its size settles.
The panel's top edge and every resize step land on whole points, so the panel stays still under the
menu bar while its height animates. Settings stays mounted after its first visit so returning to it
reuses its native controls.

## Platform support

HopUsage runs on macOS 15 (Sequoia) and later. It is built against the latest SDK and back-deploys:
on macOS 26 (Tahoe) it uses the system's Liquid Glass controls, and on macOS 15 it falls back to the
standard controls with the same behavior (the footer still pins, the buttons keep their states). Most
of those version checks live in a single file, `Support/LiquidGlassFallbacks.swift`; the exceptions are
the welcome screen (`FirstLaunchWelcomeView`) and `TooMuchTransparencyEffect`.

The release build (fork: `script/fork_release.sh`, ad-hoc signed and not notarized) ships a universal binary (arm64 + x86_64), so a single DMG runs
natively on both Apple Silicon and Intel Macs. The dev build (`script/build_and_run.sh`) stays host-arch
only — a universal dev build just doubles compile time on the maintainer's own machine for no benefit.

## Local HTTP API

A small loopback server exposes the current usage as JSON on `127.0.0.1:6736` for other local tools. See
[Local HTTP API](local-http-api.md) for the endpoints and the privacy tradeoff.
