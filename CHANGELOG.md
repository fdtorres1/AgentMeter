# Changelog

All notable changes to AgentMeter. Format follows [Keep a Changelog](https://keepachangelog.com);
versions follow semantic-ish `MAJOR.MINOR.PATCH`.

## [Unreleased]

### Added

- Set an optional limit of 1–64 workers across all pools in Planning
  preferences. The limit is off by default for new installs and upgrades.
  Active reservations and outside work count toward the limit.
- Install or repair both command-line tools from Settings. Check each
  tool's installation status and preserve existing package-managed links.
- Open a T3 catalog in Settings, verify the worker and funding for each
  route, and save task preferences without hand-editing JSON.
- Preview up to eight tasks in Usage Details. Change priorities, compare
  eligible subscriptions and see why alternatives have to wait.
- Connect a local MCP client to `agentmeter-coordinator mcp` for read-only
  quota rankings, workload previews and guidance on when to replan.
  The helper runs only while the client is connected.
- `agentmeter-coordinator capabilities --json` describes supported command
  forms, inputs, outputs, limits, side effects and error codes. Use
  `schema NAME` to export any of its 18 JSON schemas offline.
- Discover candidate workers from a T3 export and generate routing
  preferences after verifying each profile, model, funding source and task.
- `plan` and `reserve` can wait up to 60 seconds for relevant local readings.
  An optional quota policy protects interactive use across shared profiles
  and favors usable quota whose limiting window resets soon.
- Preview a batch of job outcomes with `reconcile`. Add `--apply` to release
  confirmed completions and cancellations. Usage Details shows occupied
  slots, the maximum committed cost and expired recommendations.
- `agentmeter-coordinator plan` previews T3 worker targets using the local
  workload planner and operator-verified bindings. Save allowed routes by
  task type and validate them offline with `preferences validate`.
- `reserve`, `reservations` and `release` share explicit slot and budget
  commitments across cooperating local processes. The coordinator never
  starts workers or spends funds.
- Deferred jobs include a next action per route and a time to check usage
  again when every blocking reset is known.
- `agentmeter capabilities --json` reports the installed CLI's supported
  commands, versions and workload limits. `agentmeter schema <name>` prints
  the exact recommendation, workload request or workload response schema.
  Both work offline with the app closed and agent access disabled.
- `agentmeter recommend` ranks available included quotas and explains
  exclusions using the menu’s rules. Use `--json` for a versioned report
  with shared profile groups, individual limits, expiry and credit units.
- `agentmeter recommend --json --request -` reads a queue from stdin and
  suggests assignments or deferrals. It accounts for active jobs, priorities,
  overlapping quotas and verified balances. The coordinator handles execution.
- In General settings, **Planning preferences…** lets you set the reserve,
  concurrency and reset preferences. Paid suggestions require local and
  per-request approval. The bundled agent skill includes a sample request.
- In Settings → Session Context, pin the selected session’s token count or
  percentage to the menu bar. Each monitored profile has its own capacity.
- Codex sessions are available alongside Antigravity sessions. Choose a
  profile explicitly to see the most recent request, measured input reuse
  and the context window reported by Codex when available.
- **What to use next** ranks fresh, usable quotas by reset time and shows
  overlapping limits. The menu shows up to two choices. Usage Details lists
  all eligible choices. **Show next reset** in Display settings can replace
  quota numbers in the menu bar.
- Provider problems offer **Review**, **Retry** and **Pause**. Resume a
  paused provider in Settings → Providers.
- Antigravity shows AI Premium credits when its CLI reports them. The
  optional credit count has its own timestamp in schema v1. The app
  publishes quotas before it checks credits.

### Fixed

- Concurrent first reservations can now share a newly created lock even
  when macOS briefly reports that it is missing. Read-only inspections can
  run together while waiting writers retain priority.
- Antigravity meters keep reported utilization when reset times are missing.
  The menu, details and CLI explain how to check again. Only pools with
  complete, fresh evidence qualify for assignment.
- `agentmeter --version` and `agentmeter doctor` report the installed
  version when invoked by name on PATH or through a chain of symlinks.
- The footer shows progress and distinguishes completed checks, partial
  failures and failed checks. A cached measurement keeps its own timestamp.
  The bundled CLI waits for the requested snapshot, even when checks overlap.

## [1.16.0] — 2026-12-27 (unpublished candidate)

Includes the opt-in Session Context monitor described under 1.15.0.

### Changed

- Session Context shows last-request context and one session switcher in the
  menu. A user-configured capacity enables a used or remaining meter. Usage
  Details shows exact request metrics, measured reuse and cache estimates.
- Session Context settings detect supported standard profiles, leave new
  profiles unchecked until confirmation, and support optional nicknames.

### Fixed

- Cached Codex readings keep their original measurement time in the
  menu, Usage Details and agent snapshot. A newer primary session reading
  still takes precedence.
- Limited-history guidance identifies the active blocker and clears after a
  fresh completed request establishes a cache estimate.
- Claude Code usage checks no longer ask macOS for access to Claude Code’s
  Keychain item. AgentMeter reads the current account’s saved limits, shows
  when Claude Code measured them and marks them stale after five minutes.
  Run `/usage` in Claude Code if a reading is missing or out of date.

### Added

- The menu and Usage Details explain how overlapping quota limits affect
  the next reset. In Settings → Alerts, you can turn on a reminder during
  the last 30 minutes with quota remaining or a notification when a fresh
  reading confirms recovery. Both start off.
- Settings → Providers → Codex accounts lets you review visible profiles
  that recently reported the same sign-in email. You choose which to hide.
- **Refresh automatically with Claude Code** in Settings → Providers → Claude.
  This optional switch lets AgentMeter ask the installed CLI to update
  missing or stale limits at most once every five minutes. It defaults to off.

## [1.15.0] — 2026-12-04

### Added

- Opt-in native Antigravity/T3 Session Context in the menu and Usage Details:
  explicit source/session selection, measured last-request context and cache
  reuse, and estimated cache warmth with a configurable lifetime assumption.
  Context capacity is user-configured or unknown.
- Bounded local transcript readers, profile isolation, English/Spanish UI and
  accessibility. Session metadata stays out of snapshots and CLI exports.

## [1.14.1] — 2026-12-01

### Changed

- Pace tooltips in the menu dropdown and Usage Details open after a brief
  hover or immediately on click. Moving off the pace control dismisses the
  tooltip.
- The pace button has a larger hit area and a hover highlight. The tooltip
  shows the pace status and forecast first.

## [1.14.0] — 2026-12-01

### Added

- Usage pace markers in the menu dropdown and Usage Details show how usage
  compares with the time elapsed in supported quota windows. Hover over the
  pace icon for an estimated limit time or projected usage at reset.
- The **Show pace indicator** toggle is on by default in Settings → Display.
  Pace details support VoiceOver, English, and Spanish.
- The schema-v1 agent snapshot and `agentmeter status --json` include
  optional pace, window duration, and projection fields.

## [1.13.1] — 2026-12-01

### Fixed
- **Claude provider Keychain fallback.** When `~/.claude/.credentials.json` is
  expired, missing, unreadable, invalid, or rejected (`HTTP 400`/`401` on token
  refresh or `HTTP 401` on usage fetch), AgentMeter now falls back to the
  macOS Keychain item `"Claude Code-credentials"` while skipping Keychain reads
  for valid non-expired files, allowing non-expired credentials without a
  `refreshToken`, and never retrying on `HTTP 429`.

## [1.13.0] — 2026-12-01

### Added
- **Antigravity provider (`Ag`).** Tracks Gemini and Claude & GPT 5-hour and
  weekly quota windows via the Antigravity CLI (`agy -p /usage --output-format json`)
  without reading Keychain secrets or launching browser windows.
- Prompt-free executable detection across standard `agy` install locations,
  isolated temporary working directory with a failing `open` shim, process-group
  timeout/cancellation cleanup, 5-minute success caching, 60-second failure
  cooldown, and explicit refresh cache bypass.
- English and Spanish localizations plus agent snapshot (`id: "antigravity"`)
  and `agentmeter skill` support.

## [1.12.1] — 2026-09-25

### Fixed
- Manual Refresh and CLI refresh request new Claude API reports instead of
  reusing the five-minute automatic-polling cache. Failed manual requests
  remain visible instead of being replaced by an older cached success.
- Show the Claude API report cutoff and distinguish when it was checked from
  how much usage Anthropic has reported. Flag when today's spending is absent.

## [1.12.0] — 2026-09-25

### Added
- A separate Claude API provider with Keychain key entry, organization-wide
  month-to-date spending, and input/output/cache token counts. Requires access
  to Anthropic's organization reporting API. Prepaid credits are explicitly
  unavailable via API, with a link to Console billing.
- Optional API report details in the read-only agent snapshot.

### Fixed
- Provider-specific API key guidance now appears in Settings. Failed Keychain
  saves/removals are reported, and changing a key clears the previous report.

## [1.11.6] — 2026-09-25

### Fixed
- Load localization resources from inside the installed app. Previously, launch
  could depend on a temporary build folder and crash after that folder vanished.
- Packaging now fails if the required resource bundle is missing.
- Synchronize the Codex executable cache so simultaneous account refreshes
  cannot corrupt its stored path during startup.

## [1.11.5] — 2026-09-24

### Added
- Exact reset times now include a remaining duration in parentheses, with days
  and hours, hours and minutes, or minutes. The smaller unit rounds to the
  nearest value; under a minute is shown explicitly. Countdowns update while
  the menu or Usage Details is open and are included in VoiceOver descriptions.

## [1.11.4] — 2026-09-22

### Fixed
- The menu bar panel now scrolls long provider lists while keeping Refresh,
  Usage Details, Settings, updates, Support, and Quit visible below the list.
  Its height follows the popup's display, and short lists remain compact.
- A translucent bottom fade and small down chevron indicate more providers
  below; the cue disappears when the list reaches the bottom.

## [1.11.3] — 2026-09-21

### Changed
- Agent skill (`agentmeter skill`) now explains multiple Codex accounts
  (`codex` vs `codex:<uuid>`, matching your own account by `accountEmail`),
  `planType`, and that `renewal` is billing information, not quota.

### Documentation
- New docs/CODEX_ACCOUNTS.md guide (multi-account setup, how accounts appear,
  renewal tracking, troubleshooting). README, docs/AGENT_INTERFACE.md (schema
  history, multi-account ids, refresh cadence, debugging), docs/RELEASING.md
  (actual local flow, artifact table), the agent skill, and AGENTS.md brought
  in line with 1.11.x.

## [1.11.2] — 2026-09-21

### Added
- Settings → Providers → Codex accounts now auto-discovers `~/.codex-*` homes
  that already have a Codex login and offers a one-click **Add** (label taken
  from the folder name), so accounts signed in from Terminal show up
  without retyping paths.

## [1.11.1] — 2026-09-21

### Fixed
- The "Copy login command" for extra Codex accounts now creates the home
  directory first (`mkdir -p … && CODEX_HOME=… codex login`); Codex refuses
  to start when `CODEX_HOME` does not exist yet. Paths with spaces are quoted.

## [1.11.0] — 2026-09-21

### Added
- **Multiple Codex accounts.** Add extra Codex homes in Settings → Providers
  (sign in with `CODEX_HOME=~/.codex-<label> codex login`); each account gets
  its own meter, menu bar entry (`CxW`, …), email and plan label, and snapshot
  entry (`codex:<id>`). AgentMeter never performs logins or reads tokens.
- **Live Codex data via the app-server protocol.** Codex usage now comes from
  `codex app-server` (`account/rateLimits/read`, `account/read`) — spawned for
  about a second, polled every 5 minutes — instead of only the last session
  log, which could be hours or days stale. Session logs remain the instant
  in-session update path and the offline fallback.
- **Subscription renewal tracking** for Codex accounts: record the renewal
  date and billing platform (ChatGPT / Apple / Google Play), see the expected
  next renewal as a distinct row (never mixed with usage windows), mark it
  confirmed, and get an optional reminder 1/3/7 days before.
- Snapshot schema (still v1, additive): `accountEmail`, `planType`, and
  `renewal { expectedAt, platform, confirmedAt }` per provider.
- `AGENTMETER_DEBUG=1` enables structural stderr tracing for development.

## [1.10.0] — 2026-09-21

### Added
- Agent skill: `agentmeter skill` prints a ready-to-install `SKILL.md`
  (canonical copy in docs/agent-skill/) that teaches Codex, Claude Code, and
  Cursor agents to check remaining quota before large tasks, interpret the
  snapshot, and never read credentials themselves.
- Settings → General → "Install Command-Line Tool…" symlinks the bundled CLI
  into `/usr/local/bin` (with the standard admin prompt when required) and
  shows whether `agentmeter` is already on your PATH.

### Fixed
- `agentmeter doctor` now prints balances with two decimals instead of raw
  floating-point values.

## [1.9.0] — 2026-07-28

### Added
- Agent & CLI access (opt-in, Settings → General): AgentMeter writes an
  atomic, schema-versioned `status.json` snapshot (usage numbers only, never
  credentials) to Application Support after each refresh.
- Bundled `agentmeter` CLI (`Contents/Helpers/agentmeter`, on PATH via
  Homebrew): `status [--json]`, `refresh [--wait N]`, and a redacted `doctor`
  report. The CLI is a thin read-only client — the app remains the only
  process that touches credentials or provider APIs.
- `agentmeter://refresh` and `agentmeter://details` URL actions.
- Usage Details window (⌘D from the dropdown): the same provider meters in a
  regular, resizable window — friendlier for screen sharing and
  computer-control agents.
- Schema and security model documented in docs/AGENT_INTERFACE.md.

## [1.8.0] — 2026-07-23

### Added
- VoiceOver support for the menu bar item: the rendered title now carries a
  spoken summary ("AgentMeter. Codex: 25% used. Cursor: 82% used, high
  usage…") in all display styles, including icon-only mode.
- Usage meters, balance rows, and provider sections are proper accessibility
  elements with spoken labels, values, reset times, and severity qualifiers
  ("high usage", "nearly used up", "low balance", "data is stale") that
  respect the used/remaining display setting.
- Severity is no longer color-only: meters and low balances show a small
  warning/critical symbol alongside the tinted bar and text.
- VoiceOver announcements for key actions: diagnostics copied, API key
  saved/removed, OpenRouter connected or failed.
- Copy Diagnostics now confirms visually with a checkmark.

### Changed
- Provider dashboard names and footer controls expose proper link/button
  semantics, tooltips, and accessibility labels.
- Disabled alert pickers explain that notifications must be enabled first.
- Low-balance tinting in the dropdown now follows the alert threshold setting
  instead of a hardcoded $5.

## [1.7.0] — 2026-07-23

### Added
- Key type detection: after saving or connecting an API key, Settings shows
  what kind of key it is (e.g. Venice Admin vs. Inference, OpenRouter
  management/limited/standard, Z.ai GLM Coding Plan vs. standard) with a
  plain-language summary written for non-technical users.
- An expandable "About this key" section under each saved credential explains
  what the key can do, confirms AgentMeter only reads usage/balance and can
  never spend, and links directly to the provider's key-management page.
- Least-privilege guidance: when a safer key type would work equally well
  (e.g. a Venice Inference key), AgentMeter says so instead of pushing users
  toward more powerful keys.

## [1.6.6] — 2026-07-23

### Fixed
- Venice Inference API keys now fall back to `/api_keys/rate_limits` for
  USD/DIEM balances when the Admin-only billing endpoint returns 401.
- Venice billing responses now decode the production lowercase, nullable, and
  string-encoded balance fields (not only the older uppercase test fixture).
- Venice Settings explain supported key types and the x402 wallet limitation.

## [1.6.5] — 2026-07-23

### Changed
- Z.ai credential setup is explicitly labeled as a GLM Coding Plan API key and
  explains that standard API billing/balance cannot be queried. The key field
  remains because Coding Plan monitoring itself authenticates with that key.

## [1.6.4] — 2026-07-23

### Fixed
- Z.ai no longer reports a valid standard API key as rejected when the account
  has no GLM Coding Plan. It now explains that quota monitoring is Coding
  Plan–only. Other API body errors are also reported accurately.

## [1.6.3] — 2026-07-23

### Fixed
- OpenRouter OAuth-provisioned keys now use the regular-key `/api/v1/key`
  endpoint, with account credits as optional enrichment. The previous
  implementation depended only on `/credits`, which OpenRouter documents as a
  management-key endpoint.
- OpenRouter PKCE verifier persists across app activation/relaunch during the
  browser callback; connection progress and failures are visible in Settings.
- OpenRouter Settings now offers manual API-key paste as a fallback.
- Fixed an extra parenthesis in the OpenRouter HTTP error message.

## [1.6.2] — 2026-07-23

### Changed
- Release tooling: notarization credentials now sourced from 1Password (op-sa) instead of machine-local paths. No user-facing changes.

## [1.6.1] — 2026-07-23

### Fixed
- App icon was distorted (non-square source stretched into the iconset); replaced with a correctly proportioned square icon.

## [1.6.0] — 2026-07-23

### Added
- Stale-data handling: when a refresh fails, the last-known meters stay visible
  (dimmed, with a "stale since" note) instead of being replaced by an error.
- Menu bar color states: provider entries tint yellow/red at the same
  thresholds as the meters; stale entries dim.
- Menu bar style picker: Full / Compact (worst only) / Icon only.
- Copy Diagnostics button (Settings → General): redacted troubleshooting
  report — never includes keys or tokens.
- About window with version, credits, and licenses.
- This changelog.

### Changed
- The menu bar title is now rendered as an image to support per-provider color.

## [1.5.0] — 2026-07-23

### Added
- Spanish localization; the app follows the macOS system language. All strings
  live in a String Catalog — community translations welcome.
- Homebrew tap: `brew install --cask fdtorres1/tap/agentmeter`.

## [1.4.0] — 2026-07-23

### Added
- Sparkle auto-updates with EdDSA-signed appcast served from the latest GitHub
  release. "Check for Updates…" now runs Sparkle's standard flow.

## [1.3.2] — 2026-07-23

### Changed
- Settings moved from the dropdown into a native tabbed window
  (General / Providers / Display / Alerts); the dropdown closes when opening it.
- Alert threshold labels follow the count-direction display setting.
- Provider monogram badges in Settings and the dropdown; unified footer styling.

## [1.3.0] — 2026-07-23

### Added
- Count direction display option ("% used" / "% left").
- Reset time display option (relative / exact date-time).
- Refresh on wake from sleep.
- Low-balance notifications for pay-as-you-go providers ($1/$5/$10).
- Menu bar options: per-provider visibility and compact mode.
- Click a provider's name to open its usage dashboard.

## [1.1.0] — 2026-07-22

### Added
- Five API-key providers: OpenRouter (OAuth PKCE or pasted key), DeepSeek,
  Kimi (Moonshot), Z.ai (coding-plan quota), Venice. Keys live in the macOS
  Keychain, masked in Settings, sent only to their own provider.
- Balance display for pay-as-you-go providers.
- Threshold notifications (opt-in, 70/80/90%, once per window).

## [1.0.0] — 2026-07-22

Initial release: menu bar meters for Codex/ChatGPT (5h + weekly), Cursor
(plan usage + billing cycle), Claude Code, and Gemini, with reset countdowns,
per-provider Auto/On/Off, launch at login, and zero telemetry. Signed and
notarized.
