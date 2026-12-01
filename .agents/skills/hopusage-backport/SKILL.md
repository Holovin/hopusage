---
name: hopusage-backport
description: Backport an OpenUsage (robinebers/openusage) release or beta into the HopUsage fork on the 0.7 line — review the changes grouped by feature, pick with the owner what to port, rewrite it for the 0.7 code, create the fork/v0.7-backport-v<version> branch and then replace it with a tag of the same name, and release the fork via FORK_VERSION. Use when the original ships a new release or beta, or when the owner asks for a backport.
---

# Backporting OpenUsage into HopUsage (0.7)

Complements the "Fork" section of `AGENTS.md`. Where they disagree, `AGENTS.md` wins.

## When to use
The original has shipped a new release or beta, and you need to decide what to port into the fork.

## Repository layout
- `origin` is `Holovin/hopusage`. `upstream` is `robinebers/openusage`, fetching only `main`
  (`git remote set-branches upstream main`). The original's tags exist only locally.
- `main` mirrors the original. `fork/v0.7-base` is the fork's main branch and always holds the newest backport.
- The line starts at v0.7.16 (`abf472d5`). The original was rebuilt from scratch in 0.8 (`7129ab29`), so
  cherry-picks almost never apply: features are rewritten for the 0.7 code.
- Finished backports are `fork/v0.7-backport-v<version>` tags on `origin`. The last ported release is the newest
  such tag; cross-check it against the part of `FORK_VERSION` after `-fork.`.
- Backport branches and tags share names, so use `refs/heads/…` or `refs/tags/…` in git commands.

## Steps for each release
Each `-beta.N` and each stable release is its own step. Go in order and skip none.

1. `git fetch upstream --tags`. Find the first original tag after the last backport.
2. Review: `git log --oneline --no-merges v<previous>..v<new>`. Read each commit's diff, not just its subject.
   Group the commits by feature and, for each, state: what changes for the user, whether 0.7 already has it,
   how hard the port is, and whether it touches a fork switch. Drop up front anything 0.7 already has,
   anything tied to the 0.8 UI (the Priority tab, the new layout), and anything on the "Declined" list.
3. Show the owner the candidates (A1, A2, …) and wait for their pick. Port nothing without it.
4. `git switch -c fork/v0.7-backport-v<version> fork/v0.7-base`. Always create the branch, even if nothing is taken.
5. Port. One commit per feature, `chore(fork): backport <what> from v<version>`, with
   a body that starts `Ported from <short hash>.` (one or more hashes), followed by what had to change for 0.7.
   Write it for the 0.7 code; don't bring over 0.8's architecture. Add a regression test where it fits. Update `docs/` when logic changes. Agree a new metric's
   four defaults with the owner (see `AGENTS.md`). Never add default pins for new providers.
6. Verify: `swift build`, `swift test` (0.7 has no `script/test_quiet.sh`). When the original's tests clash
   with the fork's defaults, adjust the tests to the fork's defaults. Push the branch to `origin` only on command.
7. Release — only on the owner's command (see below). The version commit goes on top of the backport branch.
8. Close — on the owner's command: fast-forward `fork/v0.7-base` to the branch and push it; tag the branch tip
   with the same name and push `refs/tags/…`; delete the branch locally and, if it was pushed, on `origin`
   (`git push origin --delete refs/heads/…`).

## Fork releases (only on the owner's command)
- Version: `0.7.<fork patch>-fork.<original version>`. The fork patch goes up by one only for a release of the
  fork's own changes with no new backport; a backport leaves it as is.
- One commit, `chore(fork): bump version to <version>`: `FORK_VERSION` plus a `## v<version>` section at the
  top of `CHANGELOG.md`, right after the intro paragraph, with `### Backported` (each item linking
  `[abcd1234](https://github.com/robinebers/openusage/commit/abcd1234)`) and/or `### Fork` lists.
  Check it with `script/fork_release_notes.sh <version>`. Without the section the build fails.
- A push to `fork/v0.7-base` that changes `FORK_VERSION` runs `.github/workflows/fork-release.yml`: it builds
  the DMG, tags `v<version>`, and publishes the Release (a pre-release when the original version is a beta).
  Never push `v*` tags by hand. If the tag already exists, nothing is released.
- The workflow builds the tip of the base, so two bumps in one push make one release. Push the next release
  only after the previous build has finished: check Actions or ask the owner. If a build failed on the runner,
  use Re-run, not a new bump.

## Fork switches — never bring back when porting
| What | Where in code |
|---|---|
| Sparkle updater | `UpdaterController.isEnabled = false`; Check for Updates shows only when `updater.isActive` |
| PostHog telemetry and crash reports | `TelemetryConfig.isEnabled = false`; it also hides the Help Make HopUsage Better switch (`SettingsScreen`) |
| iCloud Sync | `ICloudUsageSyncStore.isAvailableInThisBuild = false` |
| Spending a reset from the popover | `ResetClaims.isEnabled = false` (`ResetClaimService.swift`) |
| Quick-link buttons on cards | `ProviderLink.showsOnCards = false` |
| Report an Issue in the Options menu | `HeaderView.showsReportIssue = false` |
| Dragging metric rows | `WidgetGroupedListView.dashboardRowsReorder = false` (provider headers still drag) |
| 0.8 announcement card | removed (revert of `ad09121`) |
| Original's CI | `.github/workflows-disabled/`, dependabot off |
| Pricing supplement | `ModelPricingStore` fetches it from `fork/v0.7-base` on raw.githubusercontent, not gh-pages |

Fork defaults: Dark theme (`AppearanceSetting`), 24-hour time (`TimeFormatSetting`), Reduce Animations on
(`ReduceAnimationsSetting`), Total Spend off (`TotalSpendSetting.fallback = false`), Used meter, absolute reset
times, pacing always visible (`WidgetDataStore.defaultMeterStyle`, `.defaultResetDisplayMode`,
`.defaultAlwaysShowPacing`), nothing pinned (`DefaultLayout.pinnedMetricIDs = []`).
What is and isn't renamed: see `AGENTS.md`.

## Declined by the owner — don't suggest unless asked
- Providers and data: Ollama `/api/usage`, OpenRouter keys, ChatGPT reports, Cursor charges, Cursor unified
  accounts (`1bfd3175`), account merging, the Muse Code and Amp providers, OpenCode Console sign-in,
  Z.ai Limit Resets, Copilot on GHE.com.
- UI and behavior: the Priority tab and Priority Limits, Burning Fast (including renaming Will Run Out),
  the Use It or Lose It notification, the bar on the share image, the 30% Cutting It Close threshold, severity
  colors, the copy button on cards, 0.25 s animation speed, the reset column width, regrouped settings,
  offline refresh retry (`24a761fc`), demo data for dev builds.

## Don'ts
- Never commit to `main`. Sync it only with the Sync fork button or `git push origin upstream/main:main`, on command.
- Never push the original's tags (`v0.8…`) to `origin`.
- Without the owner's explicit command, don't change the base or run destructive git operations: reset, rebase,
  force-push, moving or rolling back `fork/v0.7-base`, deleting branches or tags.
- Without a command, don't change `FORK_VERSION` and don't push anything.
- Don't touch `pricing_supplement.json` during a backport.

## Known noise
- `CodexFallbackPricingTests.testKnownPricesAndExplicitPricingModelsWin` fails in about half of runs, as it has
  since 0.7.16: model order is nondeterministic. It doesn't mean the backport broke anything; rerun, and don't
  fix it unless asked.
