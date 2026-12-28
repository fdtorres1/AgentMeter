# Coordinator routing preferences

To create this file without editing JSON, open **Settings → General →
Set Up T3 Routing…**. Follow the [guided setup](T3_ROUTE_DISCOVERY.md#set-up-routes-in-agentmeter)
to verify workers, order alternatives and save the file. You can check it
with the same `preferences validate` command below.

## Preview routes in Usage Details

1. Open **Usage Details** (⌘D) → **Preview T3 Routing…**. If you have no
   preferences yet, choose **Set Up T3 Routing…**, verify the workers and
   save the file. Return to the preview and choose **Open Preferences…**
   (⌘O). The window remembers your selection only while it stays open.
2. To use saved readings, enable **Settings → General → Enable agent & CLI
   access** yourself. You can prepare the file and queue with access off.
3. Choose a task type, adjust its priority or use **Add Task** to try up
   to eight tasks, including repeats. Higher numbers go first. For ties,
   fewer feasible pools win, then queue order. Open **Other routes** to
   see alternatives and why a worker was skipped. To change which workers
   qualify or their saved order, edit the file in guided setup.
4. Check the limiting window, reset and recheck time. A reset alone never
   restores eligibility. Wait for a fresh measurement. Reservations still
   count after the original advice expires. Check active jobs before taking
   any separate action on holds.

This is the same local evaluation as `plan --preferences` with the saved
planning settings, no request overrides, no separate quota policy file
and an empty outside-work list. It includes local holds, shared allowances
and the optional total worker limit. A paid hold contributes its maximum
cost. The preview proposes included work only. Wallet routes require separate
authorization, caps, cost bounds and account funds. Use the coordinator
directly for outside work or a different request policy.

The window checks local files about every five seconds while previewing.
**Recheck** (⌘R) rereads them immediately. Expired advice is withdrawn
even if a read is still pending. If the preferences change, verify and
reopen the file to start a new queue. No prompts are accepted. Previewing
never requests a provider refresh, writes a snapshot, reserves or releases
a slot, launches work or changes spending permissions.

## Prepare a preferences file

Save ordered route allowlists for recurring task types in a local file. Each
route declares a specific worker instance, model, AgentMeter provider profile
and quota pool. Before using the file, verify that the worker can run that
model under the declared profile and pool and that it suits every task that
lists it. AgentMeter uses quota observations to assess funding, freshness and
capacity. The coordinator treats worker identity and model suitability as
operator attestations.

```sh
agentmeter-coordinator preferences example > routing-preferences.json
agentmeter-coordinator preferences validate --preferences routing-preferences.json --json
agentmeter-coordinator plan --preferences routing-preferences.json --json --request - \
  < docs/coordinator/routing-queue.json
```

The [example preferences](coordinator/routing-preferences.json) contain
synthetic instance and model IDs. Replace those IDs and confirm the profile
and pool for each real worker. Validation is local and checks the file's
syntax, binding scopes and declarations. On success validation prints
`{"coordinatorVersion":1,"preferencesVersion":1,"valid":true}` without
reading usage, creating a ledger or contacting T3. The planning command evaluates them against the
current AgentMeter observations. Keep prompts, account names, email
addresses, credentials, file paths and customer information out of both
inputs. Use disposable opaque job IDs and local task labels such as
`summarize`.

## Preferences v1

| Field | Contents |
| --- | --- |
| `preferencesVersion` | Required. Set to `1`. |
| `routes` | 1–128 entries. Each requires `routeId`, `providerId`, `pool`, `instanceId` and `model`. Use the exact provider profile ID and pool from AgentMeter and the worker's instance and model IDs. |
| `tasks` | 1–128 entries. Each requires a unique `taskType` and a nonempty ordered array of distinct `eligibleRouteIds` from `routes`. Define the types you use. `coding`, `review`, `research` and custom types follow the same rules. |

Each route ID is unique. Each worker instance identifies one provider
profile, and each instance and model pair has one binding. An instance
can declare different models for different pools on its profile. Distinct
routes can share a quota pool. The planner uses observed pool identities
to count shared capacity. Keep route IDs and their bindings stable while
jobs using them are in flight.

## Compact queue v1

| Field | Contents |
| --- | --- |
| `queueVersion` | Required. Set to `1`. |
| `jobs` | 1–512 entries. Supply `jobId`, `taskType` and integer `priority` from −1,000,000 to 1,000,000. Optionally supply a narrower `eligibleRouteIds` and a job `maxCostUSD`. |
| `inFlight` | Required array of 0–512 entries. Supply unique `jobId` and the actual `routeId` for every active job outside the coordinator ledger. Include its remaining `maxCostUSD` commitment for paid work. Use `[]` when nothing is running. |
| `policy` | Optional per-request overrides using the existing [workload policy](WORKLOAD_PLANNING.md#preferences). |
| `routeCosts` | Optional per-request array of `routeId` and `maxCostUSD` pairs, at most one per declared route. |

An omitted job allowlist uses the task's saved list. A supplied list narrows
the task's list and retains its saved order. Every supplied route must be
declared and allowed for that task. An empty list, an unknown task or route,
or a route outside the saved allowlist fails the batch. Job IDs must be
unique across queued and active work. Every active route must have a
binding, even when unused by the queued jobs.

Route and job IDs, pool names and task types are 1–64
ASCII characters. Start with a letter or digit and use letters, digits,
underscores or hyphens thereafter. Provider IDs additionally allow colons
and up to 128 characters. Instance IDs and model IDs must pass the same
[syntax and scope checks as explicit bindings](COORDINATOR.md#binding-rules).
Model IDs in preferences also reject consecutive periods.
Comparisons are case-sensitive. Both inputs are limited to 524,288
UTF-8 bytes each. Use literal ASCII strings without escapes and plain
decimal numbers of at most 16 characters. Nulls, unknown and repeated keys,
trailing commas, and duplicate declarations are invalid.

Costs are exact whole cents, positive for job, route and active commitments,
and bounded by $1,000,000. The optional request ceiling also accepts zero.
The preferences file has no funding policy, metered opt-in or cost fields.
Paid proposals still require explicit consent and caps in the current queue
and local app settings, enforceable cost bounds and fresh account USD
evidence. The existing planner checks both limits and accounts for active
commitments. The preference only declares where a job may run.

## Assignment

The coordinator expands the queue to an ordinary workload request and a
bindings v1 document. The expanded request can contain up to 8,192 job route
references and 524,288 bytes. Explicit workload requests still use
`plan --json --bindings FILE --request -`. Choose exactly one of `--bindings`
and `--preferences` per request. With explicit permission, replace `plan` with
`reserve` to make [local holds](COORDINATOR_RESERVATIONS.md) for the selected jobs.

Jobs compete by descending priority, then number of distinct feasible
pools, then job ID. Within a job, the saved order is the planner's input
order. The effective policy can prefer subscriptions or reorder included
options by earliest reset. Set `prioritizeExpiringQuota` to `false` in a
queue to retain the saved order among feasible included routes. Matching
can move an earlier assignment within its allowed routes to fit another job.
An unobserved, expired, exhausted or occupied pool can still cause blockers
or deferral. Replan after an expiry or when work, bindings or evidence change.

For the [example queue](coordinator/routing-queue.json), with one slot per
pool and the [synthetic test report](../Tests/AgentMeterStatusKitTests/Fixtures/workload-report.json),
the planner assigns `j2` to `build` and `j3` to `research`.
It defers `j1` because `j2` takes the shared Codex slot. Local results
depend on local evidence and policy.

Malformed inputs produce no plan. Parse the fixed error code, for example
`unknown_task_type`, `unknown_routing_route`, `routing_route_not_allowed`,
`no_compatible_routes` or `conflicting_routing_route`. Unsupported versions
use `unsupported_routing_preferences_version` or
`unsupported_routing_queue_version`. Invalid input yields a routing
validation error. A valid declaration whose observed quota is unavailable
yields the existing planner's blockers or deferral.
