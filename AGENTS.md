# AgentMeter — Agent Context

macOS menu bar app (SwiftUI, Swift Package, macOS 14+) showing AI coding usage
limits for Codex (multiple accounts), Cursor, Claude Code, Gemini, Antigravity, Claude API reporting, and
pay-as-you-go balances for OpenRouter, DeepSeek, Kimi, Z.ai, and Venice.
Public repo: https://github.com/fdtorres1/AgentMeter. Current development
line is 1.22.x (see CHANGELOG.md). Run the full suite with `swift test`.

**If `HANDOFF.md` exists in the repo root, read it first.** It is the
gitignored, machine-local session handoff (current state, pending work,
announcement drafts, environment specifics) and complements this file.

## Architecture

- One file per provider in `Sources/AgentMeter/Providers/`, each implementing
  the `UsageProvider` protocol (`id`, `displayName`, `shortCode`, `isDetected`,
  `fetch() -> ProviderUsage`, optional `assessCredential()`,
  `credentialHelpText`, `apiKeyPlaceholder`, `dashboardURL`). Built by
  `UsageStore.defaultProviders(extraAccounts:)` — the list is DYNAMIC: extra
  Codex accounts (`CodexProvider(accountConfig:)`, id `codex:<uuid>`) are
  inserted after the primary `codex`, and `UsageStore.rebuildProviders(extraAccounts:)` runs
  when `SettingsStore.codexExtraAccounts` changes.
- `UsageStore` (@MainActor ObservableObject): per-provider `ProviderState`
  (`loading`/`ready`/`stale`/`error`), refresh timer, `DispatchSource` file
  watcher on the newest Codex session file, wake/credential-change observers,
  menu bar title/entries + spoken `menuBarAccessibilityDescription`, and the
  post-refresh `StatusSnapshotWriter` call. Only the current per-provider
  check can publish results. `refresh --wait` receives a `RefreshReceipt`
  signal after a successful primary write. Visibility changes and extra
  credits writes cannot complete unrelated requests. `ProviderProblem`
  classifies recovery actions. Use `setProviderMode` for visibility updates.
  Injected provider arrays must remain isolated from default discovery.
- `NextQuota` ranks fresh usable reset windows from `ResetGuidance` and
  groups Codex profiles using recent verified identity. Both title options
  are opt-in. Use the image label clock in `App.swift` for closed menu updates.
- `SessionContextStore` is an independent, default-off Antigravity/T3 and Codex local
  transcript-metadata monitor. `SessionSourceDiscovery`, `SessionTranscriptReader`
  and `SessionSourceMonitor` bound discovery/reads and enforce selected profile
  scope; `AntigravitySessionParser` and `SessionCachePrediction` separate measured
  last-request reuse from estimated warmth. `SessionContextSummary` and
  `SessionContextDetails` share presentation and selection logic.
  `SessionContextSettings` handles bounded detection, explicit source opt-in
  and manual TTL/capacity. `CodexSessionParser` uses the last request and
  reported window. Manual capacity overrides apply per profile. No session
  data enters quota pace, alerts or snapshots.
  See `docs/SESSION_CONTEXT.md` for schema, privacy and live-validation limits.
- `SettingsStore` (UserDefaults): per-provider visibility (`auto`/`on`/`off`;
  `auto` = show only when `isDetected`), refresh interval (30s/1m/5m),
  notifications + thresholds, count direction, reset-time style, pace indicator,
  menu bar style (full/compact/icon), `agentAccessEnabled`, `codexExtraAccounts`
  (`[CodexAccountConfig]`, JSON), `subscriptionRenewals`
  (`[providerID: SubscriptionRenewal]`, JSON).
- UI: `MenuContent` (dropdown with a display-bounded scrolling provider list
  and a fixed footer; short lists shrink to their content; provider sections live in
  `ProviderUsageSections.swift` and are shared with `UsageDetailsView`, the
  ⌘D / `agentmeter://details` window), `SettingsWindow` (native tabbed
  Settings: General / Providers / Display / Alerts / Session Context; includes
  `CodexAccountsSection` with auto-discovery of `~/.codex-*` homes and
  `CodexSubscriptionSettings`), `AboutWindow`. Menu bar title is a rendered
  `NSImage` (`MenuBarTitleRenderer`) with an `accessibilityDescription`.
- Cross-cutting: `CredentialAssessment` (key-type detection + plain-language
  explainers), `UsageMeterSeverity` (shared 60/85% thresholds, symbols,
  spoken qualifiers), `NotificationManager` (`ThresholdTracker`,
  `RenewalTracker`, `ResetAlertTracker`), `SubscriptionRenewal` (anniversary math; billing dates
  are NEVER merged with usage windows), `ErrorRedaction`, `Diagnostics`,
  `DebugLog` (`AGENTMETER_DEBUG=1` stderr tracing; never credentials).
- `AgentMeterStatusKit.QuotaRules` is shared by `ResetGuidance`, `NextQuota`
  and `RecommendationEngine`. Use `StatusJSON.decode` for stored snapshots to
  preserve subsecond ordering. Saved account email cannot verify a Codex identity.
  Keep profile aliases in the same allowance. Treat credits, key limits, account
  dollars and historical spend separately. See docs/RECOMMENDATIONS.md.
- `WorkloadPlanner` uses the current report and optional snapshot
  `planningPolicy` for `recommend --json --request -`. The helper reads bounded
  stdin. Never pass prompts, account names or provider errors through the plan.
  Require the local and request opt-ins, both caps, explicit cost limits and
  fresh account USD before suggesting paid work. The execution system owns
  actual spending. Keep docs/WORKLOAD_PLANNING.md, docs/schemas,
  examples, synthetic tests and the embedded agent skill aligned.
- `maxConcurrentTotal` is a Settings-only limit across included and paid
  pools. Omit it when disabled (the default). Respect it in planning and
  admission, counting holds and outside work once. A client cannot override
  it. Keep per-pool caps independent. See docs/WORKLOAD_PLANNING.md.
- `AgentMeterCoordinatorKit` and the separate signed helper
  `Contents/Helpers/agentmeter-coordinator` consume operator-verified T3
  bindings or task preferences. `routes discover` reads a supplied T3
  export. `preferences generate` requires independent verification of the
  profile, funding, model, pool and task. Keep `capabilities --json` and
  `schema NAME` independent of stdin, settings, usage and the ledger.
  See docs/COORDINATOR_DISCOVERY.md and docs/T3_ROUTE_DISCOVERY.md.
- Settings checks and repairs both command-line helpers independently.
  Keep user files and package-managed links intact. Guided T3 setup works
  offline and requires operator confirmation of every routing choice.
  Usage Details previews up to eight tasks with the saved preferences,
  the current opt-in snapshot and local holds. Propose included work only.
  Invalidate advice on expiry, loss of access or a changed file.
  See docs/ROUTING_PREFERENCES.md.
- `agentmeter-coordinator mcp` serves two read-only tools over local stdio.
  Accept file paths only at startup. Keep discovery offline and recheck
  snapshot access on each tool call. Use the shared coordinator for previews.
  Return route indexes and retry guidance without profile, worker or job IDs.
  Never refresh, reserve, launch work or modify a client's configuration.
  Verify framing with `python3 scripts/check-mcp.py <helper>`.
  See docs/MCP.md.
- `plan` inspects active holds. `reserve` replans under the writer lock.
  `--wait-for-fresh` waits for relevant local evidence outside that lock.
  For plan and reserve, `--quota-policy` applies to one call. MCP rereads
  the startup policy file on each preview. Preserve reserves across aliases,
  check every window and use the limiting reset for burn ordering.
  Keep retry guidance and policy details outside the nested v1 plan.
  No automatic dispatch, provider access, refresh requests or spending.
- `reservations`, `release` and `reconcile` work without a snapshot. Keep
  commitments in the separate AgentMeterCoordinator Application Support
  directory. Reconciliation previews by default. Only `--apply` with
  matching original job and reservation IDs and confirmed terminal
  outcomes may release a batch. Expiry cannot release work. Usage Details
  reads aggregate totals off the main thread. Keep holds out of status.json.
  Test with injected snapshot and ledger paths in a private directory.
  See docs/COORDINATOR.md and docs/COORDINATOR_RESERVATIONS.md.
- `ResetGuidance` separates pools and requires valid, fresh measurements.
  Upcoming reset and confirmed recovery alerts are independent opt-ins.
  A reset date passing alone never establishes recovery.
- Agent/CLI interface (v1.9.0): opt-in `status.json` snapshot in Application
  Support written by `StatusSnapshotWriter` after each refresh; shared schema
  lives in the `AgentMeterStatusKit` library target; `agentmeter-cli` is a
  read-only executable product installed as `Contents/Helpers/agentmeter`.
  GOTCHA: the product MUST stay named `agentmeter-cli` and ship in `Helpers/`
  — "agentmeter" and "AgentMeter" clobber each other on case-insensitive APFS
  (both in `.build/release/` and in `Contents/MacOS/`). Schema doc:
  docs/AGENT_INTERFACE.md (additive changes only within schemaVersion 1).
  `CLIInstalledVersion` resolves the running helper's bundle independently
  of the invocation name. Keep `capabilities`, `schema` and `skill` offline
  and independent of user settings, the app process and the snapshot.
  Schema names also serve as keys in `schemaVersions`. Derive capability
  limits from the planner's validation constants. See Conventions.

## Provider data sources (validated formats)

- **Codex** (v1.11.0+): primary source is the Codex CLI app-server protocol.
  `CodexAppServerClient` spawns `codex app-server` (resolved from
  /opt/homebrew/bin, /usr/local/bin, ~/.local/bin, PATH, then `zsh -lc`),
  speaks newline-delimited JSON-RPC over stdio: `initialize` (clientInfo) →
  `initialized` notification → `account/read` (`{account:{email,planType}}`
  or `account:null`) → `account/rateLimits/read` (`rateLimits.primary/
  secondary{usedPercent,windowDurationMins,resetsAt(epoch s)}`, `credits`,
  `planType`; error "authentication required" when signed out). Pipelining
  all four lines up front is fine; skip lines without our ids. ~1 s round
  trip; process is terminated afterwards — never persistent. Polled at most
  every 5 min per account (`CodexAppServerClient.pollInterval`), cached in
  `CodexAccountCache`. Preserve its observation timestamp on cache hits.
  A newer primary log can supersede the quota reading without refreshing
  identity. Duplicate suggestions and reset reminders require a recent
  app-server sign-in observation. Extra accounts = `CodexAccountConfig` entries in
  `SettingsStore.codexExtraAccounts`, each with its own `CODEX_HOME`; the
  user signs in via `mkdir -p <home> && CODEX_HOME=<home> codex login` (Codex refuses a nonexistent CODEX_HOME) — AgentMeter never logs
  in or reads auth.json. The protocol has NO account-switch method;
  `~/.codex/accounts.json` is written by the Codex desktop app only.
  FALLBACK (primary account only): parse newest
  `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` backwards for the last
  `rate_limits` snapshot (`primary`/`secondary`, `used_percent`, `resets_at`,
  `plan_type`); also preferred when its timestamp is newer than the cache.
  `agentmeter` tracing: `AGENTMETER_DEBUG=1` (DebugLog) prints structural
  info to stderr — NOTE: when launched directly from a shell (not via `open`)
  the initial refresh may not complete; test with `open`.
- **Cursor**: reads `cursorAuth/accessToken` from
  `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
  (SQLite, read-only, queried in place — the DB is multi-GB, do not copy it).
  Cookie is `WorkosCursorSessionToken=<jwt-sub>::<token>` (percent-encoded);
  the `sub` claim MUST come from the JWT payload — the short `userId` from
  `~/.cursor/cli-config.json` only works on the legacy `/api/usage` endpoint,
  not `GET https://cursor.com/api/usage-summary`. Summary has
  `individualUsage.plan.{totalPercentUsed,autoPercentUsed,apiPercentUsed}`,
  with fallbacks to `individualUsage.overall` and `teamUsage.pooled`
  (used/limit cents) for team/enterprise accounts.
- **Claude** (`claude`): `ClaudeUsageRecord` reads `~/.claude.json` or an
  inherited absolute `$CLAUDE_CONFIG_DIR/.claude.json`. Match
  `cachedUsageUtilization.accountUuid` to `oauthAccount.accountUuid` before
  using `utilization.{five_hour,seven_day,seven_day_opus}`. Keep the original
  `fetchedAtMs` as `asOf`. Mark readings stale at five minutes and exclude
  expired windows and readings older than a day. Never retain the previous
  account’s usage on a missing or mismatched record.
  `claudeCLIUpdatesEnabled` defaults to false. On opt-in only, missing or stale
  usage for a signed-in profile may trigger the installed CLI’s experimental
  `get_usage` control request through `IsolatedCLIProcess` (15-second timeout,
  no chat input, discard output). Use the CLI's individual telemetry, error
  reporting and software update opt-outs. Preserve an inherited
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, which can prevent a fresh
  reading. Coalesce concurrent attempts and cap them
  at one every five minutes, even on failure or manual refresh. Reread the
  file afterwards. Never infer freshness from the exit code. Both the file
  format and request can change. Keep `/usage` as the manual recovery path.
- **Claude API** (`claude-api`, v1.12.0): separate from subscription Claude.
  Keychain API key must have organization reporting access. Read-only GET
  `/v1/organizations/cost_report` and `/v1/organizations/usage_report/messages`
  return organization-wide UTC monthly spend and token categories. Costs are
  decimal-string cents; convert to USD. Daily report end is next UTC midnight
  to include today's partial bucket. Paginate both reports. Cache for five
  minutes (60-second failure cooldown), keyed by credential digest and month;
  explicit menu/CLI refresh bypasses successful cached reports. Concurrent
  refreshes share a request; failed refreshes cannot reuse an old cached success.
  Actual coverage `periodEnd` comes from returned bucket ends, capped at fetch
  time, using the older of cost and token coverage. API `asOf` is last checked;
  do not claim the current day is reported just because a fetch succeeded.
  do not log keys or response bodies. No public prepaid-credit endpoint:
  explicitly unavailable plus billing link, never an estimated balance.
  `ProviderUsage.apiUsage` holds the detail; `.spent` balance supports menu
  summaries and old CLI readers. Key changes clear state and ignore old fetches.
- **Gemini**: OAuth creds from `~/.gemini/oauth_creds.json` (`expiry_date` in
  ms). Refresh via `oauth2.googleapis.com/token` with the Gemini CLI's public
  installed-app client (constants in `GeminiProvider`, split into string
  fragments only so GitHub secret scanning doesn't false-positive — Google
  documents installed-app secrets as non-confidential). Quota: POST
  `https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota` (body
  `{"project": id}` when `:loadCodeAssist` returns one); buckets have
  `modelId`, `remainingFraction` (0..1 remaining, invert for used), `resetTime`.
- **Antigravity**:
  - Prompt-free binary detection checks `~/.gemini/bin/agy`,
    `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`, `~/.local/bin/agy`, `PATH`,
    `/Applications/Gemini.app/Contents/Helpers/agy`, and
    `~/Applications/Gemini.app/Contents/Helpers/agy` using file
    existence/executable checks only.
  - Subprocess invocation runs
    `agy -p /usage --output-format json --print-timeout 25s` with
    `AGY_CLI_DISABLE_AUTO_UPDATE=true`, a private `0700` temporary working
    directory with a failing `open` shim prepended to `PATH` and
    `BROWSER=/usr/bin/false`, and `posix_spawn` process-group isolation with
    hard timeout cleanup.
  - Payload parsing reads `command.data.groups[].buckets[]` for `gemini-5h`,
    `gemini-weekly`, `3p-5h`, and `3p-weekly`, computing
    `usedPercent = clamp(0...100, (1 - remaining_fraction) * 100)`, mapping
    epoch `<= 0` `reset_time` values to `nil`, and skipping disabled buckets.
    Preserve duration for omitted or nonpositive resets. A complete pair
    with at least one absent time gets `missing_reset`. Preserve utilization
    and exclude that pool from planning and alerts. Keep malformed values
    distinct and never synthesize a reset from the window duration.
  - Caching uses a 5-minute success cache, a 60-second failure cooldown, and
    in-flight coalescing; `forceRefresh: true` bypasses cached success and
    clears the cache on failure rather than falling back to stale success.
  - After primary snapshot publication, a successful native `/usage` result
    from the same executable revision permits an isolated `/credits` check.
    `AntigravityCreditsCache` coalesces work with an independent 5-minute
    success cache and 60-second failure cooldown. A missing observation
    stays unavailable. Keep credits separate from quotas and cash balances.

## Ground rules (project's core promise — do not violate)

- Credentials are read fresh from the other apps' own stores on each refresh,
  never written to disk, never logged, never sent anywhere except that
  provider's own API. Refreshed tokens live in memory only.
- `isDetected` must be cheap and prompt-free. For Claude Code check only
  file existence. Never read Claude Code’s Keychain item or credentials
  file, call its OAuth endpoints or modify its configuration.
- No analytics/telemetry, no third-party dependencies.
- Reading the desktop app containers (Claude.app cookies, Gemini.app auth blob)
  was considered and REJECTED: values are AES-encrypted via Keychain
  "Safe Storage" keys; decrypting them is fragile and trust-damaging. The CLI
  credential files are the intended source.

## Build / test

```bash
swift build                 # NOTE: run outside the tool sandbox; SwiftPM's own
                            # sandbox conflicts and errors with "sandbox_apply:
                            # Operation not permitted". Use full permissions.
swift test                  # live tests are opt-in via env
                            # (CURSOR_LIVE_TEST=1 / CODEX_LOCAL_SESSION_TEST=1).
# CLAUDE_LOCAL_USAGE_TEST=1 reads the saved record only. CLAUDE_CLI_USAGE_TEST=1
# also asks the installed CLI for usage and can contact Anthropic.
scripts/bundle.sh [--install]   # builds AgentMeter.app (ad-hoc signed by default)
```

- CI (`.github/workflows/ci.yml`) runs build+test on `macos-15` for push/PR.
- `.github/workflows/release.yml` is manual-dispatch only; releases are cut
  LOCALLY (see runbook below), so its signing secrets are not configured.

## Release runbook (the actual, tested end-to-end flow)

Releases are cut locally. This is the exact sequence run each time — reproduce
it faithfully. Full detail in [docs/RELEASING.md](docs/RELEASING.md).

Credentials (do NOT prompt for them):
- Signing identity: `Developer ID Application: Felix Torres (77Z6XS8JU8)`
  (login keychain) — pass as `SIGN_IDENTITY`.
- Notarization (App Store Connect API key, key-id, issuer): stored in 1Password,
  fetched automatically by `release.sh` via `op-sa` (vault Sage-Openclaw, item
  "AgentMeter Notarization (App Store Connect API)"; the `.p8` is stored
  base64 in field `private key b64`). No env vars needed.
- Sparkle EdDSA signing key: login keychain item "Private key for signing
  Sparkle updates"; backed up in 1Password (vault Sage-Openclaw, item
  "AgentMeter Sparkle EdDSA Private Key").

Steps (bump `X.Y.Z`, keep `CHANGELOG.md` updated first):
1. `git add -A && git commit && git push` on `main`.
2. Run `SIGN_IDENTITY="Developer ID Application: Felix Torres (77Z6XS8JU8)" \
   AGENTMETER_VERSION=X.Y.Z scripts/release.sh`. It pulls notarization creds
   from op-sa, builds, signs (inside-out incl. Sparkle framework), notarizes +
   waits, staples, zips, and writes a signed `appcast.xml`.
3. `git tag vX.Y.Z && git push origin vX.Y.Z`.
4. `gh release create vX.Y.Z AgentMeter.zip appcast.xml --title "AgentMeter X.Y.Z" --notes ...`
   — BOTH assets; the app's SUFeedURL is `releases/latest/download/appcast.xml`.
5. Bump the Homebrew cask in the separate repo `fdtorres1/homebrew-tap`
   (`/tmp/homebrew-tap` clone): update `version` + `sha256`
   (`shasum -a 256 AgentMeter.zip`), commit, push. The cask has a `binary`
   stanza for `Contents/Helpers/agentmeter` (added in 1.9.0) — keep it.
6. Install locally to verify (`cp -R AgentMeter.app /Applications/`), tick the
   roadmap (issue #1), close the milestone.

Gotchas:
- `generate_appcast` (in `release.sh`) may trigger a macOS Keychain prompt for
  the Sparkle key if the Sparkle tool binary changed (e.g. after an SPM
  re-resolve). Approve with "Always Allow" — it blocks the release until then.
- `appcast.xml` is gitignored (build artifact); it lives only as a release asset.
- `.build/`, `*.app/`, `HANDOFF.md` are gitignored. `AgentMeter.zip` IS
  tracked (historical); `release.sh` overwrites it — run
  `git checkout -- AgentMeter.zip` before committing unrelated work.
- `/tmp/homebrew-tap` may be gone between sessions; reclone
  `https://github.com/fdtorres1/homebrew-tap` before bumping the cask.
- Running the app binary directly from a shell (for `AGENTMETER_DEBUG`) can
  leave the initial refresh incomplete; verify behavior with `open`.

## Development workflow (T3 Code)

- **One issue, one thread, one worktree:**
  - Every feature, fix, or scoped task starts from a GitHub Issue on
    `fdtorres1/AgentMeter`.
  - Each issue runs in its own dedicated top-level T3 Code thread bound to its
    own fresh git worktree and branch (e.g., `feat/<issue>-<slug>` or
    `fix/<issue>-<slug>`), starting from `origin/main` (`startFromOrigin: true`)
    for independent work or a local base for stacked/dependent work. Do not
    recycle one thread across multiple PRs or mix unrelated issues in one
    worktree.
  - Never create worktrees inside iCloud Drive (`~/Documents` corrupts
    codesigning metadata via File Provider and causes slow file hydration).
    Keep worktrees on non-iCloud local storage or `/Volumes/Felix-SSD-1`, and
    stage release signing in `/private/tmp`.
  - Link every issue filed or worked on (`link_issue`) and every PR created or
    pushed (`link_pull_request`) in T3 Code. Open one PR per issue
    (`Closes #<n>`), verify CI and review, and settle/remove the worktree after
    merge.
- **T3 Code orchestration and cost-aware delegation:**
  - The orchestrator thread owns problem framing, design decisions,
    non-overlapping file ownership, integration, git commits/pushes/PRs, release
    actions, and final verification (`swift test`, bundle checks, live testing).
  - **Optimize token spend by delegating to worker models:** Offload bounded
    exploration, implementation slices, unit tests, localization updates, and
    review-feedback fixes to lower-cost worker models rather than doing bulk
    coding or broad search directly on the orchestrator model.
  - **Verify live routes first:** Call `orchestrator_capabilities` once per
    thread before the first `delegate_task` to confirm available provider
    instances, models, and option keys (e.g., `codex` with `gpt-6.2-sol` /
    `gpt-6-luna`, `claudeAgent` with `claude-sonnet-5-5` / `claude-opus-5-5`, or
    `antigravity_antigravity_main` with `gemini-4-carbon` / `gemini-4-hydrogen` /
    `gemini-4-neon`). Never guess model IDs or silently switch providers if a
    route is unavailable.
  - **Transport selection:** Use native subagents for same-provider tasks with
    default settings; use T3 `delegate_task` for cross-provider worker models,
    explicit `target.options` (reasoning/effort/thought level), background runs,
    or isolated sub-worktrees (`isolation: "worktree"`). Keep
    `isolation: "shared"` with exclusive file ownership when running parallel
    slices inside a single issue PR.
  - **Worker brief & lifecycle discipline:** Give each worker the exact worktree
    path, exclusive file ownership (or explicit read-only scope), acceptance
    criteria, verification commands, and explicit "do not commit or push"
    instructions. Follow a running delegate's `next` guidance and yield rather
    than polling `task_status`. Use a fresh `delegate_task` for each review or
    re-check round (never `t3_thread_send`), and fix trivial review findings
    directly on the orchestrator instead of spawning a new delegate.
  - **Integration & verification gate:** Review every worker diff, run
    `swift test` (outside the tool sandbox), verify localization/skill/schema
    invariants, and live-test against an installed bundle
    (`open /Applications/AgentMeter.app`) before shipping.

## Conventions

- Keep PR titles human-readable — the release workflow uses
  `generate_release_notes: true`, so they become the changelog.
- Public issue tracking only (no Discussions). Roadmap is pinned+locked issue #1.
- Author commits with a real identity; the repo's initial history was recreated
  once to strip a secret-scanner false positive, so avoid rewriting history.
- Localization: every user-facing string goes through `L()` and gets en + es
  entries in `Sources/AgentMeter/Resources/Localizable.xcstrings`; then run
  `xcrun xcstringstool compile Sources/AgentMeter/Resources/Localizable.xcstrings
  --output-directory Sources/AgentMeter/Resources` (bundle.sh does this too).
  CLI output and docs are English-only.
- After editing `docs/agent-skill/SKILL.md` or canonical schemas under
  `docs/schemas/` or `docs/coordinator/schemas/`, run
  `python3 scripts/embed-cli-docs.py`. Commit changes to `AgentSkill.swift`,
  `CLISchemaName.swift` and `CoordinatorSchema.swift` with their sources.
  Preserve byte identity including the final newline. Keep command forms,
  effects, limits and error codes in sync with the coordinator parser.
- Snapshot schema (`AgentMeterStatusKit`): additive optional fields only
  within `schemaVersion` 1; update docs/AGENT_INTERFACE.md tables and the
  fixture test in the same change.
- Accessibility: every new meter/row is one accessibility element with a
  label + value; severity is never color-only (`UsageMeterSeverity`); state
  changes post `AccessibilityNotification.Announcement`.
