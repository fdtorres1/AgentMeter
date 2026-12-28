# Planning a batch of agent jobs

Use `agentmeter recommend --json` to inspect the available pools. Verify which
profile each worker would use, filter out unsuitable models and send the whole
queue in one request. Keep prompts, source code, account names, credentials,
paths and customer identifiers out of the request. Use disposable opaque IDs.

```sh
agentmeter recommend --json --request - < docs/examples/workload-request.json
```

The [request](examples/workload-request.json) is synthetic. The CLI uses your
local observations, so its decisions will vary. With the
[synthetic report](../Tests/AgentMeterStatusKitTests/Fixtures/workload-report.json)
the [response](examples/workload-response.json) recommends `gemini` for
`notes`, `build` for `patch` and defers `review`. The higher-priority patch
gets the shared slot. Its alias cannot run a second job. The spare has 95%
remaining in the short window but only 8% in the weekly window. Claude's
reading is stale and paid work is disabled. The report is a test fixture.
Never send it on stdin.

## Request v1

The [request schema](schemas/workload-request.schema.json) describes one UTF-8
JSON object. Set `requestVersion` to 1. Include all three arrays.

| Field | Contents |
| --- | --- |
| `routes` | 1–128 unique `routeId` values. Map each to `providerId` and `pool` from the local report. Different routes may use the same allowance. |
| `jobs` | 1–512 unique `jobId` values. Supply integer `priority` from −1,000,000 to 1,000,000 and a nonempty ordered list of distinct `eligibleRouteIds`. |
| `inFlight` | 0–512 active jobs, each with a unique `jobId` and one `routeId`. Use `[]` only when nothing is running. Active and queued IDs must be disjoint. |

Use only declared routes. Limit the batch to 8,192 eligibility entries and
524,288 bytes. Job IDs, route IDs and pool names are 1–64 ASCII letters,
digits, underscores or hyphens, starting with a letter or digit. Provider IDs
also allow colons and up to 128 characters. Comparisons are case-sensitive.
Write literal ASCII strings without escapes and ordinary decimal numbers of
at most 16 characters without exponents. Unknown or repeated keys, nulls,
trailing commas and invalid bounds invalidate the entire request. Some rules,
including cross-references, aggregate limits and wire syntax, require the
planner in addition to schema validation.

### Preferences

Enable **Settings → General → Enable agent & CLI access** and open
**Planning preferences…** to set local defaults. Saving updates the
snapshot immediately. On an older snapshot with no policy, paid suggestions
are disabled. Omit `policy` or individual settings to use local preferences. The first four
settings can be overridden per request. Paid authorization always requires
both local settings and a fresh request.

| Setting | Initial default | Effect |
| --- | --- | --- |
| `preferSubscriptions` | `true` | Search for an included assignment before considering authorized wallets. When false, paid routes keep their positions in the caller's list. |
| `prioritizeExpiringQuota` | `true` | Order included options by earliest reset, retaining caller order for ties. When false, use caller order. |
| `minimumRemainingPercent` | `10` | Every applicable window must be strictly above this percentage, from 0 to 100. |
| `maxConcurrentPerPool` | `1` | Allow 1–64 simultaneous jobs per shared pool, including active work. |
| `maxConcurrentTotal` | Off (omitted) | **Settings only.** Allow 1–64 simultaneous jobs across all included and paid pools together. |
| `allowMetered` | `false` | Both settings and request must explicitly enable metered work. |
| `maxSpendUSD` | `0` | Both ceilings must be positive. The smaller ceiling covers all active paid work and proposals together. |

### Limit total workers

Turn on **Limit total workers across all pools** in Planning preferences
and choose a maximum. New installs and upgrades start with this option off.
The per-pool limit still applies. Neither a workload request nor a routing
queue can set or override the total. Lowering it leaves running jobs and
reservations intact. New work waits until the count falls below the limit.
Turning it off removes the total constraint from subsequent plans and
admissions, even with outstanding reservations.

For example, with a total of three, one included job and one paid job
already running leave room for one new job. The highest-priority eligible
job wins. An alternative replaces its proposed assignment and consumes the
same slot. A quota reset alone cannot free a slot.

- `agentmeter recommend --json --request -` counts only `inFlight` and
  the proposed jobs. It never reads the reservation ledger. Supply **all**
  outstanding work each time. Independent recommendations can overlap.
- [Coordinator](COORDINATOR.md) previews and admissions also count each
  local hold once, even for pools absent from the queue. Declare only
  additional outside work in `inFlight` on every call.
- This coordinates cooperating clients sharing a ledger under one macOS
  user on this Mac. Other users, other machines and unreported processes
  are outside its scope. Older helpers may ignore the setting. Check for
  `workloadLimits.maxConcurrentTotal` in each helper's `capabilities --json`
  before relying on enforcement. Its value is the supported maximum, not
  the user's setting.

### Paid work

For example, with a local $5 ceiling and local paid work enabled, the following
request leaves $2 of its $3 ceiling after active work. The two-dollar job also
needs at least $3 in the observed account and a free slot.

```json
{
  "requestVersion": 1,
  "policy": { "allowMetered": true, "maxSpendUSD": 3, "maxConcurrentPerPool": 2 },
  "routes": [{ "routeId": "api", "providerId": "openrouter", "pool": "wallet" }],
  "inFlight": [{ "jobId": "j1", "routeId": "api", "maxCostUSD": 1 }],
  "jobs": [{ "jobId": "j2", "priority": 1, "eligibleRouteIds": ["api"], "maxCostUSD": 2 }]
}
```

- Declare a positive `maxCostUSD` on the job or route. If both exist, the
  planner charges the larger bound in its calculation. Supply a separate
  remaining commitment on **every** paid active job, even when paid proposals
  are disabled. Omit the cost on included active work.
- Use JSON numbers in exact whole cents up to $1,000,000. Zero is valid only
  for a policy ceiling. Use decimal arithmetic when constructing requests.
  The planner compares exact sums with the observed balance without rounding
  the balance up. It accounts for aliases together and applies the aggregate
  ceiling across wallets.
- Only a fresh metered pool with a single unambiguous account resource of
  kind `remaining`, scope `account` and unit `USD` qualifies. Credits, spend
  history, key caps and other currencies supply no spending authority.
  Included pools never switch to another funding source automatically.
- Enforce the actual cost limit, account binding, model restrictions and
  provider overage controls in the execution system. Omit a route if those
  controls cannot be enforced. Each plan is independent. Use a shared ledger
  for cumulative budgets across requests or coordinators.

## Assignment and evidence

The planner evaluates the engine's report at `evaluatedAt`. Only included
pools admitted by the engine and recognized wallets are candidates. An expired
reset needs a new measurement. A recent snapshot write cannot renew a reading.
The planner rejects future measurements and measurements at least five minutes
old. It bounds validity by the engine expiry, measurement age, applicable
resets and wallet freshness. A reserve is an admission threshold. Percentages
cannot predict token counts, job size or the headroom left after completion.

Each profile alias refers to one shared `poolKey`. The representative with the
newest reading may differ from the profile in that key. Unknown or ambiguous
routes are blocked. An active job with no reliable pool mapping, an excluded
subscription (including unverified identity), or a missing paid commitment
invalidates the batch. This avoids counting possibly shared work against the
wrong profile. Known overcommitment blocks new work against the affected
capacity. It does not cancel active work.

Jobs compete by descending priority, then fewest distinct initially feasible
pools, then ascending job ID. Direct fits come first within each search. If
necessary, the planner moves earlier assignments along a chain of compatible
pools to free a slot, keeping every previously accepted job assigned. Each
search expands a pool at most once. This bounds the work on crowded queues.
The search does not exhaustively optimize spending or try every combination
of paid commitments. A deferral can occur even when a different paid allocation
would fit.

## Reading a plan

The [response schema](schemas/workload-response.schema.json) uses
`recommendationVersion: 1`, `advisory: true` and ISO 8601 timestamps.
`decisions` contains one entry per job in original input order.

- `recommend` identifies the route, shared pool, funding, measurement and
  exclusive expiry. A metered selection includes its cost bound.
  `defer` with `no_available_route` is a successful decision.
- Join `poolKey` to `evidence` for all contributing windows, limiting window,
  remaining percentage and earliest reset, or the observed wallet balance.
  A pool can supply evidence even if a policy blocks it. A blocked route can
  lack evidence or a key.
- `alternatives` are individual replacements with the other proposed jobs
  held fixed. They do not reserve slots or money. `blocked` gives the reason
  each other candidate failed. Replan before combining substitutions.

| Reason codes | Coordinator action |
| --- | --- |
| `included_quota`, `above_reserve`, `grouped_profiles`, `excludes_opus` | Respect the group and scope. A route marked `excludes_opus` cannot justify an Opus job. |
| `metered_authorized`, `within_budget` | Recheck and enforce both limits before starting. |
| `pool_slots_full`, `below_reserve`, `exhausted`, `quota_exhausted` | Wait for a slot or fresh headroom. |
| `total_slots_full` | Wait for work to finish across any pool. Update `inFlight`, release confirmed completed holds and replan. |
| `unknown_pool`, `ambiguous_pool`, `unknown_funding`, `excluded_pool` | Verify profile bindings, scope and engine support. |
| `missing_reset` | Check Antigravity's `/usage` and refresh AgentMeter. Require fresh, complete reset data for that pool. Never infer availability from 0% used. |
| `invalid_windows`, `stale_observation`, `reset_passed`, `unverified_identity` and other engine exclusions | Resolve the missing evidence and evaluate again. Treat unfamiliar exclusions as blocked. |
| `metered_disabled`, `missing_cost_bound`, `unknown_balance`, `budget_exceeded`, `insufficient_balance` | Keep paid work deferred until authority, bounds and funds all suffice. |
| `key_cap`, `spend_only`, `empty_balance`, `unsupported_balance` | Never route paid work using a key limit, past spend, zero or an unverified balance. |

The CLI writes one plan to stdout and exits 0 even when all jobs defer.
On failure stdout stays empty. Parse `error.code` from the
[JSON error envelope](schemas/recommendation.schema.json) on stderr.
Exit 1 indicates invalid input, 2 indicates a snapshot or evaluation failure
and 5 indicates an unsupported snapshot or request version. Correct invalid
input before retrying. Use a compatible CLI and app for version mismatches.

A malformed request produces no plan. The Swift API throws
`WorkloadValidationError` with a fixed `rawValue` of `request_too_large`,
`invalid_request`, `unsupported_request_version`, `invalid_policy`,
`invalid_route`, `invalid_job`, `invalid_in_flight` or `invalid_report`.
The CLI maps an invalid internal report to `recommendation_unavailable`.
Do not log stdin or underlying decoder errors.

AgentMeter does not dispatch, switch accounts, spend or reserve anything.
Atomically claim slots and budgets in the coordinator, recheck validity before
launch and release commitments on completion. Replan on expiry, changed
bindings, changed balances or intervening work.
