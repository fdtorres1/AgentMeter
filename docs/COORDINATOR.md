# Preview a T3 queue

`agentmeter-coordinator` is a separate native helper in the app's
`Contents/Helpers` directory. It combines a queue, operator-verified worker
bindings and AgentMeter's most recent local [snapshot](AGENT_INTERFACE.md).
It never contacts T3 or a provider, launches a worker, requests a refresh,
reads credentials or T3 configuration, changes accounts or spends money.
`plan` reads local [reservations](COORDINATOR_RESERVATIONS.md) without making a hold.
Use `reserve` only for an explicit commitment shared with cooperating processes.
After execution, [preview reported outcomes](COORDINATOR_RESERVATIONS.md#reconcile-a-batch)
with `reconcile --json --request -`. Only `--apply` releases confirmed matches.

Start with [offline discovery](COORDINATOR_DISCOVERY.md). Run
`agentmeter-coordinator capabilities --json` to identify supported forms,
effects and limits. Export `agentmeter-coordinator schema NAME` for each
request, file, response and error you handle.

For a client-launched server, see [read-only MCP over stdio](MCP.md).
The client supplies only a compact queue for previews. The operator selects
preferences and any quota policy when configuring the command.

Use [Command-Line Tools in Settings](AGENT_INTERFACE.md#install-the-command-line-tools)
to make both helpers available or copy an absolute command for the bundled coordinator.

## Try the offline example

From a checkout with the test bundle built, run the example without a live
snapshot, a provider login or network access.

```sh
swift test --skip-build --filter CoordinatorCommandTests.testOfflineExample
```

For a first build, omit `--skip-build` (SwiftPM needs the project's existing
dependencies). The example feeds [request.json](coordinator/request.json) to
the command with [bindings.json](coordinator/bindings.json), a temporary copy
of [status.json](coordinator/status.json) and a fixed clock. It prints the
preview and checks it against the shared planner. Never install the example
snapshot. Only the test harness substitutes the snapshot path and time.

The synthetic `codex/shared` pool has 60% remaining and one slot. Job `j2`
wins on priority. Job `j1` defers with `pool_slots_full`. At
`2026-01-01T12:04:00Z` the identity evidence expires, even though the quota
reset is later. The complete `targets` array is

```json
[{"jobId":"j2","routeId":"build","instanceId":"codex","model":"model-id"}]
```

## Prepare a real preview

1. Enable **Settings → General → Enable agent & CLI access** in AgentMeter.
   Review the local planning preferences. Run `agentmeter recommend --json`
   to inspect profile IDs, pools, exclusions and shared aliases.
2. Separately inspect T3's `orchestrator_capabilities` for the intended
   environment. Verify the exact provider instance ID and model ID together.
   Confirm which signed-in profile, funding source and pool that instance
   actually uses. Check model suitability, required permissions and overage
   controls independently. Neither a matching display name nor available
   quota proves any of these facts. Omit unverified routes. If no eligible
   route remains, hold the job outside the queue.
3. Create a trusted local bindings file. Each row attests to that mapping.
   Replace the synthetic IDs below with the exact verified values.

```json
{
  "bindingsVersion": 1,
  "bindings": [
    {"routeId":"build","providerId":"codex","pool":"shared","instanceId":"codex","model":"model-id"}
  ]
}
```

4. Prepare one [v1 workload request](WORKLOAD_PLANNING.md#request-v1).
   Include only work outside the coordinator ledger in `inFlight`. Use opaque job IDs and
   list only suitable routes in each job's `eligibleRouteIds`. Keep prompts,
   task descriptions, account names, paths and secrets out of both inputs.
   Worker and job IDs can appear in the preview.
5. From the directory containing your files, run the helper and close stdin
   after one JSON object. It reads the bindings and then the current snapshot
   after EOF, so slow input cannot extend old observations.

```sh
/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator \
  plan --json --bindings bindings.json --request - < request.json
```

For recurring job types, use [routing preferences](ROUTING_PREFERENCES.md)
with `--preferences FILE` instead of `--bindings FILE`. Both `plan` and
`reserve` accept this format. The saved file grants no spending authority.
You can [discover candidate routes from a T3 export](T3_ROUTE_DISCOVERY.md)
and generate preferences after confirming each binding and task allowlist.

For either routing format, add [`--quota-policy FILE`](QUOTA_POLICY.md)
to protect a shared pool or favor included quota whose limiting windows
reset soon. Supply it to both `plan` and `reserve`. The optional
`quotaPolicy.pools` explains the ordering and floors by `poolKey`.

## Total workers across pools

Both routing formats respect the optional [total worker limit](WORKLOAD_PLANNING.md#limit-total-workers)
from Planning preferences. For a synthetic example, use the
[limited snapshot](coordinator/status-total-limit.json) with the
[preferences](coordinator/routing-preferences.json) and
[queue](coordinator/routing-queue.json) at the snapshot time. Each pool
allows two workers, but the total is one. Only `j2` gets a target.
The other jobs show `total_slots_full` and `wait_for_slot`, including
`j3` on the unused research pool. Run this example with
`swift test --filter CoordinatorFreshnessTests.testTotalAcrossPools`.

The total includes outstanding holds and declared outside work. A preview
leaves those counts unchanged. Admission checks them again under the writer
lock using the latest snapshot. After a confirmed completion, release the
hold or update the outside work list, then replan. `--wait-for-fresh` waits
for evidence only. It does not queue for a free worker.

## Waiting for fresh evidence

Both commands return immediately by default. To allow an automatic update
time to arrive, add `--wait-for-fresh SECONDS` once, with a whole number
from 1 through 60. This works with either routing format.

```sh
agentmeter-coordinator plan --json --bindings bindings.json --request - \
  --wait-for-fresh 10 < request.json
agentmeter-coordinator reserve --json --preferences preferences.json --request - \
  --wait-for-fresh 15 < queue.json
```

The helper reads stdin once. Its first pass inspects current holds without
creating any, then checks the queue. An included assignment needs no wait.
For a deferred job, a stale eligible subscription or an otherwise authorized
stale wallet can justify waiting. A paid fallback also waits for a stale
subscription that the policy prefers. A fixed spending restriction, a
full slot, an impossible 100% reserve or measured exhaustion alone never
starts a wait. If a stale profile prevents accounting for outside work or
an existing hold, the helper can wait for that profile too.

During the wait the helper reads only the local snapshot, about four times
per second. It never requests a refresh or holds a ledger lock. It waits for
the affected profiles and pools to have complete new evidence together in
one publication, or for the monotonic deadline. A new `generatedAt`, credits
update, unrelated profile or partial window pair cannot complete the wait.
A newer verified Codex identity can restore an otherwise fresh session
reading. A fresh observation of exhaustion also answers the check.

After waiting, the helper reloads the routing file and evaluates the whole
queue once with current policy, observations and commitments. `reserve`
does the final evaluation and admission under the writer lock. Another
process can take a slot while this one waits. Timeout uses the same v1 output
and errors as an immediate check at that time. Jobs can still defer, an
authorized paid route may win, and unresolved active work can still fail
the batch. Expired observations never gain extra validity. The wait limit
covers observation time, separate from reading stdin and lock contention.

Run the deterministic command tests with
`swift test --filter CoordinatorFreshnessTests`. They use synthetic files,
a private ledger and simulated time. No running app is required.

## Binding rules

The request retains its [wire limits](schemas/workload-request.schema.json),
including the 524,288-byte cap. The bindings file accepts 1–128 rows and at
most 131,072 bytes. Both inputs require literal ASCII strings without escapes,
unique known keys, no nulls and no trailing commas. Use regular files for
bindings and snapshot. The helper rejects final symlinks and snapshots over
4 MiB. The executable always uses AgentMeter's standard snapshot location.

- Match `routeId`, `providerId` and `pool` exactly, including case, for **every**
  declared route. An extra binding is allowed and fully validated. Repeated
  routes, missing bindings, or an instance claiming two profiles invalidate
  the file. An instance/model pair can identify only one pool. Several
  instances can still consume one allowance.
- Use the request's identifier syntax for routes, providers and pools. Instance
  and model IDs have 1–128 ASCII characters, start with a letter or digit and
  also allow `_`, `-`, `.` and `:`. Models may have one vendor prefix separated
  by a literal `/` (no colon in the prefix, both parts start alphanumeric).
  Supply a concrete model. The helper rejects `auto`, `default` and `unknown`
  even after a vendor prefix. Verify that other IDs cannot select a model
  dynamically. Use unprefixed family IDs for Claude and Antigravity.
- The helper checks the following scope constraints before planning, including
  for alternatives and active work. It preserves the original ID spelling.

| Profile and pool | Model scope assumed by this preview |
| --- | --- |
| `codex` or `codex:<uuid>`, `shared` | Operator-verified Codex model. Explicit Claude and Gemini families are incompatible. |
| `claude`, `shared` | Explicit `claude-sonnet` or `claude-haiku` family with optional numeric version components before or after the family. Opus and ambiguous aliases are rejected even without a separate Opus reading. `excludes_opus` stays visible when reported. |
| `antigravity`, `gemini` | `gemini-` family |
| `antigravity`, `thirdParty` | `claude-` or `gpt-` family |
| `openrouter`, `deepseek`, `moonshot` or `venice`, `wallet` | Operator-verified metered model. A route must also pass the planner's funding checks. |

## Review and stop

For `plan` on exit 0, require `coordinatorVersion: 1`, `dryRun: true` and an advisory
[workload plan](schemas/workload-response.schema.json) in `plan`. Join each
`targets` entry to a recommended decision by **both** `jobId` and `routeId`.
Compare `instanceId` to T3's `target.providerInstanceId` and `model` to
`target.model` in the verified environment. No fallback instance, model,
account or task text is supplied. A valid all-deferred preview has no targets.

Inspect `plan.decisions[].blocked` and join `poolKey` to `plan.evidence`.
Count aliases together. Check the exclusive `validUntil` before relying on
any recommendation. Never promote a blocked route or combine alternatives
without replanning. If a binding, capability, commitment, policy or reading
changes, or evidence expires, repeat verification and rerun the whole queue.
A passed reset alone cannot restore eligibility.

Read [retry guidance](RETRY_GUIDANCE.md) from `retryGuidance[jobId][routeId]`
for deferred jobs. An optional `recheckAfter` tells the caller when to seek
fresh usage for that route. Replan before acting. Both `plan` and `reserve`
return this map, including an empty object when all jobs were assigned.

[Metered proposals](WORKLOAD_PLANNING.md#paid-work) require both opt-ins, both
positive caps, an explicit cost bound and fresh account USD. Active paid
commitments consume the available budget. Credits, key limits and reported
spend cannot fund a recommendation. Stop at review. No preview grants
dispatch or payment authority, or protects against other simultaneous work.

Failures leave stdout empty and write a fixed JSON error to stderr, for example
`{"coordinatorVersion":1,"error":{"code":"binding_mismatch"}}`.

| Exit | Codes and action |
| --- | --- |
| 1 | Fix `invalid_arguments`, `bindings_unreadable`, `bindings_too_large`, `invalid_bindings`, `binding_mismatch`, `ambiguous_binding` or the [workload input error](WORKLOAD_PLANNING.md#reading-a-plan). |
| 2 | Check agent access and the saved observation for `snapshot_missing`, `snapshot_unreadable`, `snapshot_invalid` or `recommendation_unavailable`. |
| 5 | Match versions for `unsupported_request_version`, `unsupported_bindings_version` or `snapshot_unsupported`. |
