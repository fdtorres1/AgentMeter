# AgentMeter Agent & CLI Interface

AgentMeter exposes a read-only local interface for scripts and coding agents.
The menu bar app handles provider access, including requests to providers’ own
CLIs. The `agentmeter` CLI reads a snapshot file and can ask the app to
refresh via URL schemes. The separate [coordinator helper](COORDINATOR.md)
matches an advisory plan to operator-verified T3 instance and model IDs.
It runs locally and has its own versioned envelope.
Its optional [MCP stdio mode](MCP.md) exposes a smaller read-only view of
quota and batch decisions. It has no refresh or reservation commands.

## Security model

- **Opt-in**: snapshot writing is disabled by default (`Settings → General → Enable agent & CLI access`).
- **No credentials**: the snapshot contains usage percentages, reported API spend/token counts, balances, Antigravity credit counts, and redacted error strings.
- **CLI is read-only**: `agentmeter` never imports Security/Keychain, never performs network I/O, and never reads provider credential files.
- **App is sole handler**: only the running AgentMeter app refreshes usage and writes `status.json`.
- **Session data excluded**: Session Context has separate opt-in settings and is never included in the snapshot, CLI output or copied diagnostics. Agent access does not grant transcript access.

## Snapshot file

| Property | Value |
|----------|-------|
| Path | `~/Library/Application Support/AgentMeter/status.json` |
| Format | JSON, UTF-8 |
| Dates | ISO 8601 |
| Current schema | `schemaVersion: 1` |

The file is written atomically after a refresh completes (visible providers only).
Overlapping refreshes publish together once the latest checks finish. Pausing a
provider removes it from the file immediately. A later Antigravity credits
reading may trigger a second write. Neither update completes an unrelated
`refresh --wait` request. Check each provider's `state` and `asOf` for freshness.
The file is deleted when agent access is turned off.

### Schema v1

Top-level object:

| Field | Type | Description |
|-------|------|-------------|
| `schemaVersion` | `Int` | Always `1` for this schema |
| `generatedAt` | `String` (ISO 8601) | When the snapshot was written |
| `appVersion` | `String` | AgentMeter app version |
| `providers` | `[ProviderStatus]` | Visible providers, in display order |
| `planningPolicy` | `WorkloadPolicy?` | Local batch preferences, as configured in Settings → General → Planning preferences |
| `planningPolicy.maxConcurrentTotal` | `Int?` | Optional local maximum across included and paid pools, 1–64. Omitted when off, including upgrades. Requests cannot change it. |

The optional policy uses the [workload policy fields](WORKLOAD_PLANNING.md#preferences).
A missing policy uses the initial defaults and disables paid suggestions.
The CLI evaluates each request against the policy in the latest snapshot.
Saving the settings republishes that snapshot without fetching provider data.
The plain ranking is independent of these batch preferences.

`ProviderStatus`:

| Field | Type | Description |
|-------|------|-------------|
| `id` | `String` | Provider id: `codex`, `cursor`, `claude`, `claude-api`, `gemini`, `antigravity`, `openrouter`, `deepseek`, `moonshot`, `zai`, `venice`. Extra Codex accounts are `codex:<uuid>` (stable per account for as long as it is configured). |
| `displayName` | `String` | Human label (extra Codex accounts: `Codex — <label>`) |
| `state` | `String` | `ready`, `stale`, `error`, or `loading` |
| `windows` | `[WindowStatus]` | Rate-limit windows |
| `balance` | `BalanceStatus?` | Pay-as-you-go balance, if any |
| `asOf` | `String?` (ISO 8601) | Data timestamp. Claude Code uses the saved measurement time. Claude API uses the last check time. See `apiUsage.periodEnd` for report coverage. |
| `staleSince` | `String?` (ISO 8601) | Present when `state` is `stale` |
| `error` | `String?` | Redacted error message for `error` / `stale` |
| `accountEmail` | `String?` | Signed-in account email — Codex accounts only (added in 1.11.0) |
| `planType` | `String?` | Plan / tier label as shown in the app's plan capsule (e.g. `Pro`, `Pro Lite`, `Ultra`, `Credits`, `Inference key`); present for any provider that reports one (added in 1.11.0) |
| `renewal` | `RenewalStatus?` | User-entered subscription renewal — billing information, NOT a usage window; do not use it for quota decisions (Codex accounts; added in 1.11.0) |
| `apiUsage` | `APIUsageStatus?` | Claude organization API usage report, when available; does not represent prepaid credits |
| `antigravityCredits` | `AntigravityCreditsStatus?` | Last available AI Premium credits observation from the Antigravity CLI |
| `codexIdentity` | `CodexIdentityStatus?` | Recent sign-in evidence for this profile, independent of the quota observation |
| `codexCredits` | `CodexCreditsStatus?` | Codex provider credits from the app-server, independent of the quota windows |
| `subseconds` | `Object?` | Optional fractional seconds for observation and reset times, described below |

`CodexIdentityStatus`

| Field | Type | Description |
|-------|------|-------------|
| `groupId` | `String` | An existing Codex profile ID shared by profiles with the same recently observed sign-in. Treat it as opaque within this snapshot. |
| `observedAt` | `String` (ISO 8601) | Time of the successful app-server observation |
| `expiresAt` | `String` (ISO 8601) | Exclusive upper bound on sign-in evidence, at most five minutes after observation |

The app compares recent sign-ins locally. A matching sign-in suggests a
possible shared allowance but cannot establish workspace equivalence. Neither
a saved `accountEmail` nor a session log verifies a sign-in. Cached checks
retain the original timestamps. A newer log can update quota without renewing
identity or credits.

`CodexCreditsStatus`

| Field | Type | Description |
|-------|------|-------------|
| `remainingCredits` | `Number?` | Explicit nonnegative count, including zero. Omitted for unlimited credits. |
| `unlimited` | `Bool` | Whether the provider reported unbounded credits |
| `asOf` | `String` (ISO 8601) | Time of the credit observation |

Missing or invalid counts do not imply zero. Use `codexCredits` for Codex
credit information. Its older `balance.currency` display prefix may be `$`.

The optional `subseconds` object preserves the order of observations made
within one second without changing legacy ISO strings. Add each present
fraction in [0, 1) to its corresponding date. Keys are `asOf`, `observedAt`
and `expiresAt` (the latter two for `codexIdentity`), `creditsAsOf` for the
provider's credit observation, and `resetsAt`, an array aligned with
`windows` with nulls for whole seconds or absent resets. `StatusJSON.decode`
applies these fractions.

`AntigravityCreditsStatus`:

| Field | Type | Description |
|-------|------|-------------|
| `remainingCredits` | `Number` | Reported nonnegative credit count, which may be fractional. Zero is a reported empty balance. |
| `asOf` | `String` (ISO 8601) | When the credits were observed, independently of the quota windows |

An omitted `antigravityCredits` means a reading is unavailable or still pending.
The credits are non-monetary, with no currency field or percentage conversion.
The app checks credits after a native quota response from the same CLI revision.
An upgrade link, when recognized, appears only in the app.
Automatic refreshes reuse a credits observation for up to five minutes. Manual
refreshes recheck credits after the main refresh, subject to a 60-second failure
cooldown. Use `antigravityCredits.asOf` to check the age of a credit count.

`APIUsageStatus` (Claude organization API report):

| Field | Type | Description |
|-------|------|-------------|
| `costUSD` | `Number` | Reported cost in USD, excluding Priority Tier costs |
| `inputTokens` | `Int` | Uncached input tokens; cache reads and cache creation are reported separately |
| `outputTokens` | `Int` | Output tokens |
| `cacheReadTokens` | `Int` | Cache-read input tokens |
| `cacheCreationTokens` | `Int` | Cache-creation input tokens |
| `periodStart` | `String` (ISO 8601) | Start of the current calendar month in UTC |
| `periodEnd` | `String` (ISO 8601) | Exclusive coverage cutoff from returned cost/token bucket ends (older of the two), capped at fetch time; empty reports use periodStart |
| `currency` | `String` | `USD` |
| `prepaidCreditsStatus` | `String` | `unavailable`; no actual available credit amount is exposed |
| `costExcludesPriorityTier` | `Bool` | `true` for this report |

The report is organization-wide and covers returned data for the current UTC
calendar month. `periodEnd` is the shared cutoff; either endpoint may contain
newer totals. If the cutoff is at or before today's UTC midnight, today's
totals are not yet fully reported, even when `asOf` is recent. Token categories
are separate: `inputTokens` excludes
cache-read and cache-creation tokens. API reporting may lag; `prepaidCreditsStatus`
does not imply a balance or remaining credit amount. The `claude-api`
`balance` field remains a spend-style compatibility value (`kind: "spent"`).

`RenewalStatus` (added in 1.11.0):

| Field | Type | Description |
|-------|------|-------------|
| `expectedAt` | `String` (ISO 8601) | Next expected renewal date |
| `platform` | `String` | Billing platform (`chatgpt`, `apple`, `google`, `other`) |
| `confirmedAt` | `String?` (ISO 8601) | When the user last confirmed the date on the billing platform |

`WindowStatus`:

| Field | Type | Description |
|-------|------|-------------|
| `label` | `String` | Window name (e.g. `5h`, `Weekly`) |
| `pool` | `String?` | Machine scope within a provider. `shared`, `gemini`, `thirdParty`, or the separate Claude `opus` constraint. |
| `usedPercent` | `Number` | Used percent, 0–100 (always “used”, not “remaining”) |
| `resetsAt` | `String?` (ISO 8601) | Reset time, if known |
| `windowDurationSeconds` | `Number?` | Known duration of the window in seconds |
| `pace` | `String?` | `under`, `on`, or `ahead` when enough window time has elapsed to classify pace |
| `expectedUsedPercent` | `Number?` | Expected percent used at `generatedAt`, when pace is eligible |
| `projectedEndPercent` | `Number?` | Average-rate projection for percent used by reset, when estimable |
| `projectedLimitAt` | `String?` (ISO 8601) | Average-rate estimate of reaching 100% before reset, when estimable |

Pace fields are computed for each snapshot at `generatedAt`, independent of the
Display setting for the menu bar indicator. A known positive finite duration
may be present even when pace cannot be classified. Pace requires a known reset,
a positive duration, a reset remaining within that duration, and at least 1%
of the window elapsed. The `under`/`on`/`ahead` classification uses a 5
percentage-point deadband around expected usage. Projections require a positive
used percentage below 100% and at least five minutes or 2% of the window elapsed.
`projectedLimitAt` is included whenever the average rate reaches 100% before
reset, including when pace is inside the classification deadband.

`BalanceStatus`:

| Field | Type | Description |
|-------|------|-------------|
| `amount` | `Number` | Balance or spend amount |
| `currency` | `String` | Symbol prefix (e.g. `$`, `¥`) |
| `kind` | `String` | `remaining` or `spent` |
| `unit` | `String?` | Provider-confirmed unit such as `USD`, `CNY`, `DIEM` or `codex_credit`. The display symbol cannot supply this field. |
| `scope` | `String?` | `account`, `key` or `organization`. Missing scope gives no evidence of usable account funding. |

### Shared recommendation rules

`RecommendationEngine.evaluate(_:at:)` evaluates one snapshot against a supplied
clock. The menu shares its window validation, profile grouping and ordering.
The engine makes no requests and cannot authorize work or spending. The
recommendation report omits emails, labels, plans, paths, error messages,
billing dates, session data and unknown provider IDs. The raw status snapshot
still includes display and account fields.

- Only `ready` observations aged at least zero and less than 300 seconds
  qualify. Rewriting the file cannot extend a measurement. Every applicable
  window needs an explicit pool, 0–100% used, a known duration and a future
  reset at most one duration plus five seconds from the measurement.
  A passed reset requires a new reading. Exhaustion in either overlapping
  window blocks that pool.
- Codex `shared` accepts one `5h`, `weekly` or `30d` window or a `5h` and
  `weekly` pair. Claude `shared` and the independent Antigravity `gemini` and
  `thirdParty` pools each require the pair. Claude advice does not establish
  Opus availability. Legacy windows without explicit scope cannot qualify.
- Each Codex profile needs current sign-in evidence. Within a group, the
  newest complete observation **as a whole** controls the result. An
  incomplete or exhausted newest reading blocks fallback to older readings.
  Tied observations must agree on limits. The lowest profile ID breaks equal
  ties. `providerIds` starts with the representative and lists eligible
  aliases. Count the allowance once. The opaque `poolKey` uses the lowest
  participating profile ID followed by `/` and the pool code.
- Included pools rank by earliest reset, then representative ID and pool.
  `remainingPercent` describes the tightest window. `earliestResetAt`
  describes the first reset, which can belong to another window. Pace and
  projections are descriptive only. `validUntil` is exclusive and bounded by
  the earliest contributing measurement expiry, reset or identity expiry.
- Credit resources use `codex_credit` or `antigravity_ai_premium_credit`
  with their own five-minute expiry. Zero remains zero. Missing, invalid or
  expired resources are omitted. Unlimited credits have no amount. Credits
  never unlock exhausted quota. The Antigravity pools share one account
  credit reading.
- The separate `metered` list accepts only positive, fresh `remaining`
  account amounts with explicit `USD` units in a `wallet` pool. OpenRouter
  account credits, available DeepSeek USD balances and accessible Venice USD
  balances can qualify. Key caps, spend, unverified access and ambiguous
  currencies cannot. A wallet alone still yields `defer`.

| Reason codes | Meaning |
|--------------|---------|
| `included_quota`, `grouped_profiles`, `excludes_opus` | Included allowance, possible shared sign-in, or a separate Opus constraint |
| `metered_balance`, `empty_balance`, `key_cap`, `spend_only`, `unsupported_balance` | Account dollars, known zero, key allowance, historical spend or insufficient funding evidence |
| `not_ready`, `stale_observation`, `missing_observation`, `future_observation` | State or measurement time prevents use |
| `unverified_identity`, `conflicting_observations` | Missing or expired sign-in evidence, or unresolved ties |
| `unsupported_pool`, `unsupported_usage`, `invalid_window`, `incomplete_windows`, `reset_passed`, `exhausted` | Pool cannot be evaluated or has no headroom |
| `unsupported_provider`, `duplicate_provider`, `future_snapshot`, `unsupported_schema` | No supported mapping or inconsistent input |

### Example

```json
{
  "appVersion": "1.11.2",
  "generatedAt": "2026-09-21T07:30:00Z",
  "providers": [
    {
      "accountEmail": "you@example.com",
      "asOf": "2026-09-21T07:29:58Z",
      "displayName": "Codex",
      "id": "codex",
      "planType": "Pro",
      "state": "ready",
      "windows": [
        { "label": "5h limit", "resetsAt": "2026-09-21T10:00:00Z", "usedPercent": 42 },
        { "label": "Weekly limit", "resetsAt": "2026-09-28T05:12:00Z", "usedPercent": 17 }
      ]
    },
    {
      "accountEmail": "work@example.com",
      "asOf": "2026-09-21T07:29:59Z",
      "displayName": "Codex — work",
      "id": "codex:2F1A6C1E-8B3D-4E6F-9A0B-1C2D3E4F5A6B",
      "planType": "Pro Lite",
      "renewal": {
        "confirmedAt": "2026-09-01T14:00:00Z",
        "expectedAt": "2026-10-03T00:00:00Z",
        "platform": "apple"
      },
      "state": "ready",
      "windows": [
        { "label": "Weekly limit", "resetsAt": "2026-09-25T18:40:00Z", "usedPercent": 62 }
      ]
    },
    {
      "balance": { "amount": 8.06, "currency": "$", "kind": "remaining" },
      "displayName": "OpenRouter",
      "id": "openrouter",
      "planType": "Credits",
      "state": "ready",
      "windows": []
    },
    {
      "displayName": "Z.ai",
      "error": "Z.ai key is valid, but this account has no GLM Coding Plan",
      "id": "zai",
      "state": "error",
      "windows": []
    }
  ],
  "schemaVersion": 1
}
```

Notes for consumers:

- Window labels are localized. Use `id`, `pool` and `windowDurationSeconds`
  for supported quota mappings.
- `usedPercent` is always *used*; the app's "count down" display setting does
  not affect the snapshot.
- Codex `asOf` is the time of the last live app-server read (or the newest
  session-log event when the fallback is in use).

### Schema stability

Within `schemaVersion` 1, changes are **additive only** (new optional fields). Breaking renames or semantic changes require incrementing `schemaVersion`.

| App version | Schema change |
|-------------|---------------|
| 1.9.0 | Schema v1 introduced |
| 1.11.0 | Added optional `accountEmail`, `planType`, `renewal` on `ProviderStatus`; extra Codex accounts appear as `codex:<uuid>` providers |
| 1.12.0 | Added optional Claude API `apiUsage` report on `ProviderStatus` |
| 1.14.0 | Added optional usage pace and exhaustion estimate fields on `WindowStatus` |
| 1.17.0 | Added optional `antigravityCredits` on `ProviderStatus` |
| Unreleased | Added optional Codex identity and credits, observation fractions, window pools, balance units and scopes, and planning preferences |

## URL schemes

Registered scheme: `agentmeter://`

| URL | Behavior |
|-----|----------|
| `agentmeter://openrouter?...` | OAuth callback (existing) |
| `agentmeter://refresh` | Triggers refresh when agent access is enabled |
| `agentmeter://details` | Opens the Usage Details window |

## Install the command-line tools

Open **Settings → General → Command-Line Tools…** and choose **Install or
Repair Tools**. It checks `agentmeter` and `agentmeter-coordinator`
independently against the copy of AgentMeter you opened. Missing links go in
`~/.local/bin` without administrator access. Existing links to this copy,
including Homebrew links, are kept. AgentMeter leaves conflicting files,
unknown links and installations outside `~/.local/bin` in place. After moving
the app, reopen it from its new location and use the same action to repair
direct links in `~/.local/bin` to the missing `AgentMeter.app`. Use the
original installer to repair a broken system or package-manager link.

The sheet checks common install locations and absolute entries in the app’s
inherited `PATH`. From the terminal where you’ll use the tools, check what
your shell finds.

```sh
command -v agentmeter
command -v agentmeter-coordinator
```

If either resolves to a different command or your shell can’t find it, use
**Copy Bundled Command** for that helper. It copies an absolute invocation
of the bundled executable with `--help`. These commands work when the app
is in `/Applications`.

```sh
'/Applications/AgentMeter.app/Contents/Helpers/agentmeter' --help
'/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator' --help
```

To try the links by name in the current shell session, run
`export PATH="$HOME/.local/bin:$PATH"` and repeat the checks above. AgentMeter
does not edit shell configuration. After resolving a conflict, use **Check
Again** and retry. Installation is available with agent access off. Turn on
**Enable agent & CLI access** separately when you want to publish usage snapshots.

## CLI (`agentmeter`)

```
agentmeter capabilities [--json]
agentmeter schema <name>
agentmeter status [--json]
agentmeter recommend [--json]
agentmeter recommend --json --request - < workload.json
agentmeter refresh [--wait SECONDS]
agentmeter doctor
agentmeter skill
agentmeter --version
agentmeter --help
```

| Command | Description |
|---------|-------------|
| `capabilities` | Describe the installed CLI, with a versioned discovery report via `--json` |
| `schema <name>` | Write a named JSON Schema shipped with the CLI |
| `status` | Print human-readable table (default) or raw JSON (`--json`) |
| `recommend` | Rank included pools, show metered observations and explain exclusions. See [recommendations](RECOMMENDATIONS.md) and the [JSON schema](schemas/recommendation.schema.json). |
| `refresh` | Ask the running app to refresh. With `--wait N`, wait up to N seconds for the app to write the requested snapshot. |
| `recommend --json --request -` | Read one [workload request](WORKLOAD_PLANNING.md) from stdin and return per-job recommendations or deferrals. |
| `doctor` | Redacted environment and snapshot report |
| `skill` | Print the agent skill markdown for Codex, Claude Code, or Cursor |

### Offline discovery for coordinators

Run discovery before requesting usage data. These commands work offline
without a running app, Agent Access, a snapshot, or the source tree. They
read no user settings or credentials and make no provider calls.

```sh
agentmeter capabilities --json
agentmeter schema recommendation
agentmeter schema workload-request
agentmeter schema workload-response
```

| Capability field | Meaning |
|------------------|---------|
| `capabilitiesVersion` | Discovery contract version. Version 1 allows additive fields and command forms. Check this version before using the report and ignore fields you do not recognize. |
| `cliVersion` | The installed helper's version, also shown by `agentmeter --version`. Standalone development builds may report `dev`. |
| `commands` | Command tokens mapped to lists of supported argument forms. An empty argument list means the command can run by itself. Substitute a listed schema name for `<name>` and a nonnegative integer for `<seconds>`. The literal `-` means stdin. Use the listed forms as written. |
| `schemas` | Exact, case-sensitive names accepted by `agentmeter schema`. |
| `schemaVersions` | Look up each exported name directly. `recommendation` and `workload-response` use `recommendationVersion`. `workload-request` uses `requestVersion`. The extra `status` entry gives the snapshot's `schemaVersion`. Only names in `schemas` are exportable. |
| `workloadLimits` | Request size in bytes, maximum route, job and active assignment counts, and eligibility bounds per job and per request. Also reports the per-pool and Settings-only total concurrency ceilings, the USD ceiling for cost bounds and policy caps, the positive endpoint of the symmetric priority range, and byte and nesting limits. These are validation bounds. See the [workload interface](WORKLOAD_PLANNING.md) for request rules and authorization. |
| `discovery` | `offline` and `readOnly` describe these discovery commands. |
| `recommendations` | `advisory` and `readOnly` describe recommendation and planning commands. `executesJobs`, `spendsMoney`, and `reservesCapacity` are false. The coordinator enforces capacity and spending decisions. |

Before planning a batch, check for `capabilitiesVersion == 1` and the exact
argument list `["--json", "--request", "-"]` in `commands.recommend`.
Check both workload names in `schemas` and their versions in `schemaVersions`.
If either version is unfamiliar, stop before submitting the queue. A supported
command says nothing about the availability of a current usage snapshot.

For a successful schema export, stdout contains the canonical file bytes
including the final newline. Only the listed names are accepted. Invalid
names, extra arguments or invalid flags return exit 1, with guidance on
stderr and empty stdout. If an older helper lacks discovery, use its
`--help` and version-matched documentation before choosing a fallback.

After editing the canonical schemas or agent skill, run
`python3 scripts/embed-cli-docs.py` from the repository root. Tests verify
that the resulting embedded text matches the source files byte for byte.

### Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success, including a valid recommendation to defer |
| 1 | Usage error or invalid workload request |
| 2 | Missing, unreadable or invalid snapshot, or data unavailable |
| 3 | AgentMeter not running (`refresh` only) |
| 4 | Refresh wait timed out |
| 5 | Unsupported snapshot or workload request version for `recommend` |

`status` prints a staleness warning when `generatedAt` is older than 10 minutes.

For `--wait`, the CLI adds a random request UUID to the refresh URL and listens
for a matching local Darwin notification. The app signals only after a successful
write, even when the snapshot reports provider errors. The signal carries no
provider data. Use the CLI bundled with the running app. Older apps do not send
this acknowledgment and the wait will time out.

### Refresh cadence

The app refreshes every 30 s / 1 min / 5 min (user setting) and on wake, and
Codex updates instantly during CLI activity via a file watcher. Live Codex
app-server reads are capped at one per 5 minutes per account regardless of the
refresh interval; `agentmeter refresh` triggers a normal refresh, which reuses
the cached app-server reading if it is younger than 5 minutes. For Claude API
and Antigravity, explicit menu/CLI refresh (`agentmeter refresh` or the Refresh
button) bypasses the five-minute success cache. Automatic polling retains
caching; retries after failures wait through a one-minute cooldown.

The repeating timer can start just before the first observation. With a
60-second interval, the fifth tick can still see a cache age just under
300 seconds. AgentMeter also schedules one check when the earliest visible
Codex profile or Antigravity quota cache expires. It groups profiles already
due and uses the normal cached fetch. A newer Codex session log does not
move the app-server deadline. Overlapping reads share a request, including
across a wake. Failed Codex polls count toward the five-minute limit and
the primary profile can still read local logs. Failed checks leave retries
to the regular refresh path. Sleep cancels the pending timer and wake
checks visible providers again. No extra provider or CLI access is enabled.
During a slow check, expired evidence remains ineligible. The separate
[coordinator wait](COORDINATOR.md#waiting-for-fresh-evidence) can observe
the next publication without requesting a refresh.

For Claude Code (`claude`), every refresh rereads Claude Code’s saved limits.
Check `state` and `asOf` even when `generatedAt` has just changed. At five
minutes the reading becomes `stale`. Windows that have reset, readings older
than 24 hours and readings for a different account are excluded. No account ID
or plan is exported for this provider. A missing reading can be populated by
running `/usage` in Claude Code.

Only users who enable **Refresh automatically with Claude Code** allow the
app to ask that CLI for an update. Neither the Refresh button nor
`agentmeter refresh` overrides this setting or the five-minute cooldown.

### Debugging

`AGENTMETER_DEBUG=1` in the app's environment enables structural tracing to
stderr (refresh completion per provider, Codex app-server success/failure).
It never prints credentials. Note that launching the app binary directly from
a shell can leave the initial refresh incomplete; prefer
`open /Applications/AgentMeter.app` for real-world behavior and use the
snapshot/CLI to observe it.

## Agent skill

`agentmeter skill` prints the AgentMeter agent skill markdown to stdout (exit 0).
Install it into your coding agent's skill directory, for example:

```bash
mkdir -p ~/.codex/skills/agentmeter
agentmeter skill > ~/.codex/skills/agentmeter/SKILL.md

mkdir -p ~/.claude/skills/agentmeter
agentmeter skill > ~/.claude/skills/agentmeter/SKILL.md

mkdir -p ~/.cursor/skills/agentmeter
agentmeter skill > ~/.cursor/skills/agentmeter/SKILL.md
```

The canonical source in this repository is `docs/agent-skill/SKILL.md`; the CLI
embeds the same bytes at build time (a test enforces byte identity).

## Codex multi-account specifics

Extra Codex accounts are configured in Settings → Providers → Codex accounts
and monitored through separate `CODEX_HOME` directories. See
[CODEX_ACCOUNTS.md](CODEX_ACCOUNTS.md) for setup. From an agent's point of
view each account is an independent provider entry. To find *your own*
account's entry, compare `accountEmail` with `codex login status` (run with the
same `CODEX_HOME` you are executing under), or match the home you were started
with to the label the user chose.
