# HopUsage

> **HopUsage is an unofficial fork of [OpenUsage](https://github.com/robinebers/openusage).** It is not
> the official OpenUsage and is not endorsed by or affiliated with its author.

Track your AI coding subscriptions from the macOS menu bar — native Swift edition.

## What This Fork Changes

HopUsage stays on OpenUsage **0.7.16**, the last version that tracks spend and tokens from local logs,
and adds on top:

- **Backported fixes** from OpenUsage 0.8.x (Claude Max and Ultra plan names, Claude Extra Usage in
  your billing currency, Antigravity's Gemini quotas, Ollama free plans, Grok pay-as-you-go in dollars,
  named rate limit resets, Cursor shown as Grok Build, and more — see the [changelog](CHANGELOG.md)).
- **[Copilot](docs/providers/copilot-cli.md) & [Gh Copilot](docs/providers/copilot.md).** The
  original card (renamed **Gh Copilot**) only reads the token of an editor plugin
  (`~/.config/github-copilot`) or the GitHub CLI (`gh`), never the login of the GitHub Copilot
  desktop app and `copilot` CLI (`~/.copilot`), so it can show a different account or none. The
  **Copilot** card reads the app's login and adds its spend per day, for the current billing period,
  and per model. On both, Credits also shows its dollar equivalent (`23% · $4.37`).
- **API Usage rows:** billed API spend of an OpenAI organization on Codex cards, of an Anthropic
  organization on Claude cards, and an API Balance row on the OpenCode card (a workspace's last 30
  days of Zen spend, without Go plan usage, and its Zen balance left), with a per-project or per-model breakdown on hover. Off by
  default on Claude and OpenCode, On Demand on Codex; add a key in Customize.
- **Server Resets alert:** a notification when a limit changes unexpectedly before its scheduled
  reset — usage drops (an early reset, a plan upgrade, a claimed reset) or the reset time moves.
  The Notifications header has a Send Test Alert button.
- **Early reset note:** `• Reset was 14:20` beside a card's name when its limits were reset before
  their scheduled time. It stays until you have seen it and started using the limits again.
- **A denser dashboard:** the provider header sits inside its card; metric bars drop their titles
  and name the metric in the reading (`12% session`), with the run-out time and projection in the
  bar's tooltip; Claude's Fable limit shares the Weekly row and its tooltip
  (`12% weekly, 25% Fable`); shorter reset times with two-digit hours (`today 07:50`, `Wed 11:11`,
  `1 Jan 10:00`); On Demand rows follow on a card's other rows with no divider line or gap, and a
  click on any empty spot of the card shows or hides them (a caret in the header's middle appears on
  hover); the Rate Limit Resets row and Codex's Extra Usage row hide while they read
  zero, and a limit whose window hasn't begun shows no reset time; the footer shows `Updated 3m ago` and the version under a line in the panel's background color, and the Options
  items sit in every right-click menu. Shared screenshots match the dashboard card, without a tagline,
  and **Share Screenshot ▸ All** puts every provider card in one image, open or collapsed as on the dashboard.
- **Different defaults:** Dark theme, 24-hour time, Reduce Animations on, Total Spend off, Used meter
  style, absolute reset times, pacing always visible, nothing pinned to the menu bar, and the provider order
  Claude, Codex, Antigravity, OpenCode, Copilot, Grok Build, then the rest alphabetically.
- **Fork build:** telemetry, self-updates, and iCloud Sync are switched off (the app is signed without
  an Apple developer certificate and isn't notarized); model prices are fetched from this repository
  instead of the original project's site, and also cover Claude Opus 5.6 and Sonnet 5.6 and
  Antigravity's Gemini 4 models (Argon, Carbon, Neon, Hydrogen), whether its logs name them with the
  version or without.
- **Removed:** the Use button for Claude's and Codex's rate limit resets (use `/rate-limit-options` in
  Claude Code, or the Codex CLI's reset picker), the Claude Sonnet weekly limit, Codex's Spark limits,
  the quick-link buttons on provider cards (Status, Dashboard, Usage), and dragging metric rows on the
  dashboard (reorder them in Customize instead).

For everything else — providers, features, settings — read the
[OpenUsage 0.7.16 README](https://github.com/robinebers/openusage/blob/abf472d5dbb23645c3afbb5a0c7429606ffbdcd7/README.md)
and this repository's [docs](docs/README.md).

## Installation

Download the DMG from [Releases](https://github.com/Holovin/hopusage/releases) and drag HopUsage to
Applications. The build is universal (Apple Silicon and Intel) but not notarized by Apple, so macOS
blocks it on first launch. Run this once in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/HopUsage.app
```

There is no Homebrew cask, and the app does not update itself; see [Updates](docs/updates.md). macOS
asks for Keychain access again after every update, because the build is signed without a developer
certificate. Requires macOS 15 (Sequoia) or later.

Or build it from source:

```sh
./script/build_and_run.sh
```

That stages and launches `dist/HopUsage.app`.

## Coming From OpenUsage

HopUsage has its own app name, bundle id, and data folder, so it installs next to OpenUsage without
clashing — but it doesn't see OpenUsage's data:

- macOS asks again for access to each provider's Keychain login.
- Settings, layout, and pinned metrics start from HopUsage's defaults.
- Saved history (such as Grok Build's spend history and the log-scan cache) starts empty. To keep it, quit
  both apps and copy the contents of `~/Library/Application Support/OpenUsage` into
  `~/Library/Application Support/HopUsage`. This works best from OpenUsage 0.7.x.

## Fork Releasing

A release is cut by changing [FORK_VERSION](FORK_VERSION) on `fork/v0.7-base`, for example to
`0.7.16-fork.0.8.0` (the fork's own patch number, then the last original release that was backported;
the patch number goes up for a release with only the fork's own changes), together with that
version's section in [CHANGELOG.md](CHANGELOG.md). The push runs
[fork-release.yml](.github/workflows/fork-release.yml): it runs the tests, builds a universal, ad-hoc signed DMG with
`script/fork_release.sh`, tags the commit, and publishes a GitHub Release. No secrets, no Developer ID,
no notarization.

## Contributing

This is a personal fork: features and providers belong in the original project, and fork-specific
fixes are welcome here. Read [CONTRIBUTING.md](CONTRIBUTING.md) first. Report security issues privately
per [SECURITY.md](SECURITY.md). The OpenUsage name and logo are covered by the
[trademark policy](TRADEMARK.md).
