---
name: agentmeter
description: Recommend quota pools and plan batches of agent jobs using local AI coding limits and API balances (Codex, Cursor, Claude Code, Gemini, Antigravity, OpenRouter, DeepSeek, Kimi, Z.ai, Venice) through the local AgentMeter menu bar app before starting large or long-running tasks. Use when planning work that will consume significant model quota, when choosing between providers, when a rate-limit or quota error occurs, or when the user asks how much usage they have left.
---

# AgentMeter usage check

AgentMeter is a macOS menu bar app that tracks AI coding usage limits. It
exposes a read-only snapshot through the `agentmeter` CLI. Use it to avoid
starting work you cannot finish within the user's remaining quota.

## When to use

- Before a large task: multi-file refactors, long agentic loops, batch jobs,
  anything likely to run for many turns.
- When a provider returns a rate-limit or quota error.
- When the user asks about their usage, limits, balance, or reset times.
- When deciding which provider or model to route work to.

Check once per decision. Recheck when the evidence expires or the workload changes.

## Commands

Start a new integration with offline discovery. These commands work even
with Agent Access disabled or the app closed.

```bash
agentmeter capabilities --json
agentmeter schema recommendation
agentmeter schema workload-request
agentmeter schema workload-response
```

Check for `capabilitiesVersion == 1`. For a queue, verify that
`commands.recommend` includes `["--json", "--request", "-"]` and that
`schemaVersions["workload-request"]` and `schemaVersions["workload-response"]`
are both 1. Use the exported schemas and `workloadLimits` to check the
request. If discovery is unavailable, inspect `agentmeter --version` and
`agentmeter --help`. Defer planning if you cannot verify support.

With Agent Access enabled, read the saved observations as needed.

```bash
agentmeter recommend --json   # advisory quota ranking
agentmeter recommend --json --request - < workload.json   # advisory batch plan
agentmeter status --json      # detailed usage and balances
```

If either command is missing from PATH, check **Settings → General →
Command-Line Tools** for its verified location. The two commands may be
in different directories. Check these common locations for `agentmeter`.

```bash
~/.local/bin/agentmeter
/opt/homebrew/bin/agentmeter
/usr/local/bin/agentmeter
/Applications/AgentMeter.app/Contents/Helpers/agentmeter
```

For `agentmeter-coordinator`, replace the final name in these paths.
If a name resolves to an unrelated program, use the absolute path from
**Copy Bundled Command** and replace `--help` with the intended arguments.

Exit codes:

| Code | Meaning | What to do |
|------|---------|------------|
| 0 | Success, including `decision: "defer"` | Read stdout. Defer when there is no suitable, authorized pool. |
| 1 | Invalid arguments or workload | Read the guidance on stderr. For `recommend --json`, check `error.code`. |
| 2 | Snapshot or data unavailable | For a missing snapshot, check Settings → General → "Enable agent & CLI access". For other failures, use the error code. |
| 3 | App not running (`refresh` only) | Ask the user to launch AgentMeter. |
| 4 | Refresh timed out (`refresh --wait` only) | Treat the requested update as unconfirmed. |
| 5 | Unsupported snapshot or workload version | Check that the CLI and app versions match. |
| 127 / not found | Command unavailable in this shell | In Settings → General → Command-Line Tools, use "Install or Repair Tools" or "Copy Bundled Command". |

If the snapshot is unavailable, report that quota could not be checked.
Never work around a missing snapshot by reading `~/.codex`, `~/.claude`,
Cursor's local database, OAuth credential files, or the Keychain, and never
call provider APIs yourself. The snapshot is the only sanctioned source.

## Using recommendations

`recommend --json` reads the saved snapshot without refreshing. It returns a
versioned advisory report on stdout. For errors, read `error.code` on stderr.

- Bind routes to a verified provider ID and pool using your own authorized route
  inventory. Filter for model suitability and task permissions before choosing
  among ranked pools. If the binding is uncertain, defer that route.
- Count all `providerIds` in a row as one `poolKey`. Check active work against
  the applicable limits before assigning a job. The report makes no reservation.
- Check every window, the measurement time and `validUntil`. Rerun expired
  decisions against a new observation. A passed reset needs a new measurement,
  and percentages cannot tell you how many jobs will fit.
- Review `excluded[].reasonCodes` for blocked pools. A valid defer is an
  instruction to wait or revisit the constraints. If a refresh is useful and
  authorized, request it separately and reassess once.
- Treat metered observations and extra credits as funding evidence. Spending
  requires authorization, a verified route and budget enforcement outside the
  recommendation. Never infer approval from a positive balance.

## Plan a queue

Use `agentmeter recommend --json --request -` for a single batch. Send one
versioned JSON object on stdin and close the pipe. This example assumes you
have verified both routes, both are suitable for the notes job, and nothing
is running.

```json
{
  "requestVersion": 1,
  "routes": [
    {"routeId": "build", "providerId": "codex", "pool": "shared"},
    {"routeId": "gemini", "providerId": "antigravity", "pool": "gemini"}
  ],
  "inFlight": [],
  "jobs": [
    {"jobId": "notes", "eligibleRouteIds": ["gemini", "build"], "priority": 1},
    {"jobId": "patch", "eligibleRouteIds": ["build"], "priority": 2}
  ]
}
```

1. Use the provider IDs and pool names from the current report. Send only
   opaque IDs and constraints. Keep prompts, paths, account names and
   credentials out of the request. Higher priorities go first. For running
   work include one `{"jobId":"existing","routeId":"build"}` entry per
   assignment in `inFlight`. Declare those routes too. Use unique job IDs.
2. Omit `policy` to keep local defaults for included work. Initially each
   window must have more than 10% left and each pool gets one concurrent job.
   The optional Settings-only `planningPolicy.maxConcurrentTotal` counts
   included and paid jobs together. Never send it in a request. Check for
   `workloadLimits.maxConcurrentTotal` in each helper's capabilities before
   relying on it. The read-only helper sees only the work you declare.
   Preserve the user's reserves and priorities. Treat `excludes_opus` as a
   restriction on which jobs can use the shared Claude pool.
3. Leave paid routes disabled unless explicitly authorized. They require
   **Allow paid suggestions** in AgentMeter, a positive local per-plan cap,
   and an explicit request policy such as
   `{"allowMetered":true,"maxSpendUSD":2}`. Supply a positive `maxCostUSD`
   per paid route or job and a remaining cost bound on every active paid job.
   Enforce cost and overage controls independently. Never convert provider
   credits or key caps into available dollars.
4. Check `recommendationVersion == 1` and `advisory == true`. Match
   `decisions[]` by `jobId`. Use only eligible, verified `routeId` values
   with `decision == "recommend"`. Inspect `evidence` by `poolKey` and check
   `validUntil` before launch. For `defer`, inspect `blocked[].reasonCodes`.
   Claim slots and budget atomically in the coordinator. Replan when active
   jobs, bindings or measurements change. Alternatives compete for capacity.
   AgentMeter never reserves a slot, spends money or launches a worker.

## Read-only MCP

If the operator configured `agentmeter-coordinator mcp` in a trusted local
stdio client, use `tools/list` to discover its schemas. Call
`agentmeter_recommend` with `{}` for included quota before slot checks.
For `agentmeter_preview`, send the v1 routing queue directly as arguments.
Only use task types the operator verified. File paths belong exclusively
in the launch command (`--preferences FILE`, optional `--quota-policy FILE`).
Never submit prompts, credentials or account details.

Check JSON-RPC errors and `isError` before reading `structuredContent` or
its JSON text equivalent. Both tools need agent access. Preview accounts
for holds and outside work. Match zero-based `jobIndex` and `routeIndex`
to the input jobs and operator's saved routes. On defer, check
`blockedReasonCodes` and `retryGuidance`. Each group lists `routeIndexes`,
`actions` and an optional `recheckAfter`. Seek fresh evidence at most
once per continuously deferred job and route at or after that time.
Otherwise wait for a relevant change. Replan before using new evidence.
Stop on missing setup, expired evidence or changed mappings.
Results grant no dispatch or spending authority and never hold slots.

## Preview T3 targets

The separate `agentmeter-coordinator` executable lives beside `agentmeter`
in the app's `Contents/Helpers` directory. Before reading usage or operating
on holds, run `agentmeter-coordinator capabilities --json`. Require both
`capabilitiesVersion` and `coordinatorVersion` 1. Look up the exact command
form in `commands`, including `readOnly`, `ledger`, `files`, `stdin` and
`stdout`. Check `limits`, `workloadLimits` and `schemaVersions`. Export each
needed schema by exact name, for example
`agentmeter-coordinator schema planning-response`. Both discovery commands
work offline without stdin, settings, snapshot or ledger. Validate the full
response and check its operation-specific `dryRun` value. On failure, validate
stderr against the `error` schema and match `error.code` to `errorExitCodes`.
Only `reserve`, `release` and `reconcile --apply` can change holds. Require
explicit authorization for those operations. Inspect after uncertain writes.

For a verified T3 environment, use
`agentmeter-coordinator plan --json --bindings bindings.json --request - < workload.json`.
Supply a `bindingsVersion: 1` file whose `bindings` array pairs each
`routeId`, `providerId` and `pool` with an exact `instanceId` and `model`.
Verify the instance, model, profile and funding source independently.
Require `coordinatorVersion == 1` and `dryRun == true`. Join `targets` to
recommended decisions in `plan` by both job and route ID. Never dispatch
a deferred job. A preview grants no authorization to run work or spend.

For guided setup, direct the user to Settings → General → Set Up T3 Routing.
When asked for a catalog, save just the `structuredContent` object from the
intended T3 environment’s `orchestrator_capabilities` result in a new private
JSON file outside the repository. Give the user the local path. Keep the
contents out of chat. The user verifies the mappings in AgentMeter and
saves preferences. The catalog alone cannot verify an account or quota.

For recurring tasks, `agentmeter-coordinator preferences example` prints a
sample. To use a T3 capability export, run
`agentmeter-coordinator routes discover --catalog FILE --json`. Confirm the
exact account, funding, pool and task allowlist independently before running
`agentmeter-coordinator preferences generate --catalog FILE --verified FILE --json`.
Use the `structuredContent` object as the catalog. The coordinator reads it
offline and prints preferences without granting spending authority. Check the file
with `agentmeter-coordinator preferences validate --preferences FILE --json`.
Use `--preferences FILE` in place of `--bindings FILE` and send
`{"queueVersion":1,"jobs":[{"jobId":"j1","taskType":"coding","priority":1}],"inFlight":[]}`
on stdin. A job can narrow its task's routes. Keep funding and cost bounds
in the current queue.

For explicitly authorized coordination, `reserve` takes the same inputs as
`plan` and creates local holds. Include only outside work in `inFlight`.
Inspect `agentmeter-coordinator reservations --json` after any interruption.
Use `agentmeter-coordinator release --json --id ID` only when the job finished,
was cancelled or never started. `validUntil` expires advice, never a hold.
Neither command runs jobs. The separate `agentmeter recommend` command is
stateless and cannot see these holds.

For batch cleanup, preview with
`agentmeter-coordinator reconcile --json --request - < outcomes.json`.
Send `outcomesVersion: 1` with 1–512 `outcomes` (131,072 bytes maximum).
Each report needs the original `jobId`, the exact returned `id` as
`reservationId` and an execution-system `outcome`. Only confirmed `completed`
or `cancelled` pairs qualify. Keep `running`, `interrupted` and `unknown` work.
Review `results` in input order. Only with release authorization, repeat with
`--apply` and check `releasedCount`. Conflicting reports keep their hold.
After a lost response, inspect again. Never substitute a newer reservation ID.

For operator-selected reserves or burn-before-reset ordering, pass
`--quota-policy FILE` on every coordinator `plan` and authorized `reserve`
with either routing format. For example, this v1 file protects 20% on the
primary Codex pool and favors included headroom resetting within an hour.

```json
{"quotaPolicyVersion":1,"burnBeforeResetMinutes":60,"reserves":[{"providerId":"codex","pool":"shared","minimumRemainingPercent":20}]}
```

Omit the horizon for reserves alone. Join `quotaPolicy.pools` by `poolKey`.
Every window must exceed the strictest applicable floor across aliases.
Burn mode favors more headroom above the floor when all currently tightest
windows reset within the horizon. Check the final decision, blockers and
expiry even for `burnRank` 1. Never drop an unresolved protection to get a
plan. This option cannot authorize paid work or guarantee a job will fit.

For a short gap during an automatic update, add `--wait-for-fresh 10`
to `plan` or `reserve` (1–60 seconds, immediate by default). It watches
local evidence only and never triggers a refresh. No slots are held for
the waiting queue. Check the final plan, funding, targets and any new
reservations even after timeout. Stale active work can still block planning.

For deferred jobs, read `retryGuidance[jobId][routeId].actions`.
`wait_for_slot` needs completion or release. For `total_slots_full`,
work in any pool can free a slot. Update outside work and release only
confirmed terminal holds before replanning. For `check_usage_after_reset`,
seek fresh measurements at or after `recheckAfter` and replan. Use at most
one timed check per continuous deferral. Otherwise wait for a relevant
change in evidence, active work, permissions, policy or route availability.
Never infer recovery from time alone or retry a job automatically.
For Antigravity `missing_reset`, ask the operator to check `/usage` and
refresh AgentMeter. Treat the affected pool as unavailable until both reset
times are present and fresh, even when it shows 0% used.

## Reading status output

Top-level fields: `schemaVersion` (1), `generatedAt` (ISO 8601), `appVersion`,
`providers[]` and optional `planningPolicy`.

Each provider:

- `id`, `displayName`
- `state`: `ready`, `stale` (last known data; a fetch recently failed),
  `error`, or `loading`
- `windows[]`: rate-limit windows with `label`, `usedPercent` (0–100, always
  *used*, never remaining), and `resetsAt` (ISO 8601, optional). Optional
  `windowDurationSeconds` reports the known window duration. When enough time
  has elapsed, `pace` is `under`, `on`, or `ahead`, and `expectedUsedPercent`
  reports expected usage at `generatedAt`. Average-rate estimates may include
  `projectedEndPercent` (projected usage by reset) or `projectedLimitAt` (when
  the limit is estimated to be reached before reset). These fields describe
  the snapshot time and are independent of the app's Display toggle.
- `balance` can describe an account, key cap or spend. Require explicit
  `unit`, `scope` and `kind` before interpreting a number. The currency
  symbol is for display. Codex and Antigravity credits are separate.
- Claude `apiUsage` (optional): organization-wide USD spending and separate
  input, output, cache-read, and cache-creation token counts for the current
  UTC calendar month. `periodEnd` is the shared reporting cutoff from returned
  cost/token buckets; either report may contain newer totals. A recent `asOf`
  only confirms a recent check, not that today's usage is included.
  This is reported spend, not available
  prepaid credits; `prepaidCreditsStatus` is `unavailable`, and costs exclude
  Priority Tier. The API report may lag actual usage.
- `asOf`, `staleSince`, `error` (redacted message) where applicable
- `accountEmail` and `planType` (Codex): which signed-in account and plan the
  entry belongs to
- `renewal` (optional): the user's subscription *billing* renewal date. This is
  not a usage window — never treat it as quota, and do not mention it unless
  the user asks about billing.

Multiple Codex accounts: the user may monitor several Codex subscriptions.
The default account has `id` `codex`; extra accounts have ids like
`codex:<uuid>`. Use a route binding you already know to be accurate. If you
cannot identify the route, report the available usage without claiming it
belongs to the current worker. Keep account emails and labels private.

For status, if `generatedAt` is more than 10 minutes old, run
`agentmeter refresh --wait 15` once, then read the snapshot again. Do not
refresh more than once per task.

## Interpreting usage and balances

- Any window with `usedPercent` ≥ 85: warn the user before starting, quote the
  `resetsAt` time, and suggest waiting or using a provider with more headroom.
- 60–85: proceed, but mention the headroom and prefer smaller, committable
  steps so partial progress survives a limit.
- `balance.kind == "remaining"` below about 2 currency units: warn the user.
- `stale` or `error` states: mention that the number may be outdated; do not
  treat it as zero or as unlimited.

Report in one line before proceeding, for example:
"Codex weekly 55% used (resets Aug 4), Cursor 8% used, OpenRouter $1.13 left —
fine to proceed, but OpenRouter is nearly empty."

## Do not

- Do not modify `status.json` or anything under
  `~/Library/Application Support/AgentMeter/`.
- Do not read credentials or call provider APIs to get usage yourself.
- Avoid repeated checks when the observations and queue have not changed.
