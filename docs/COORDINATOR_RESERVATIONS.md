# Local coordinator reservations

Only cooperating processes using the same local ledger share holds. The
coordinator records commitments. It never launches workers, signs in, changes
provider state or spends money. A dry run grants no capacity. The read-only
`agentmeter` helper and its usage snapshot stay separate.

## Coordinator contract

| Operation | Effect |
| --- | --- |
| `agentmeter-coordinator reserve --json --bindings FILE --request -` | Replan under the lock. Commit all selected jobs together and return the newly created IDs. Deferred jobs receive no hold. |
| `agentmeter-coordinator reservations --json` | Inspect active rows without creating files. |
| `agentmeter-coordinator release --json --id ID` | Remove exactly one active reservation by its returned UUID, including after cancellation. An unknown ID fails. |
| `agentmeter-coordinator reconcile --json --request -` | Preview a batch of execution reports against the current holds. |
| `agentmeter-coordinator reconcile --json --request - --apply` | Recheck under the writer lock and release all confirmed matches in one replacement. |

`reserve` returns `coordinatorVersion: 1`, `dryRun: false`, `plan`, `targets`,
[`retryGuidance`](RETRY_GUIDANCE.md) and `reservations` containing only newly held jobs, possibly none. Check that
all returned targets match the intended jobs before relying on a reservation.
`reservations` returns `coordinatorVersion: 1` and the full `reservations` array.
`release` returns `coordinatorVersion: 1` and one `released` row. Errors use the
[coordinator error envelope](COORDINATOR.md). Invalid IDs and job conflicts exit 1.
Other ledger failures exit 2.

Use disposable [workload v1](WORKLOAD_PLANNING.md) job IDs. Supply only
additional work in `inFlight`. A job must occur once across the ledger, that
list and the queue. Each coordinator must keep reporting outside work until
it ends. To make a commitment visible across processes, reserve it here.

With the optional [total worker limit](WORKLOAD_PLANNING.md#limit-total-workers),
each hold, outside job and new claim uses one slot across all pools. The
coordinator applies the current snapshot's `maxConcurrentTotal` under the
writer lock and checks the count again before accepting a batch. Carry
that value unchanged into the effective policy. It is never stored on a
hold. Lowering the limit cannot invalidate existing holds, and disabling
it leaves their per-pool and paid constraints in force.

Check `validUntil` again before launch. On expiry, stop and replan with fresh
evidence. **A deadline never releases a slot or money.** Release only after
confirming the job finished, was cancelled, or never started. If the process
died or its acknowledgement was lost, inspect the ledger and reconcile the
job ID with the execution system before retrying. Never assume an interrupted
call failed. A release does not cancel a worker or refund any charges.

## Reconcile a batch

Keep the `jobId` and `id` returned by `reserve` together in the execution
system. Report that original `id` as `reservationId`. Never look up a new ID
by job name to fill in a missing value. A later job can reuse the name.
Only report `cancelled` after cancellation is confirmed. A cancellation
request, lost connection or worker timeout leaves the outcome uncertain.

Use the [synthetic example](coordinator/outcomes.json) as a format guide.
Supply only verified reports from the execution system. Neither operation
requires T3, a snapshot, bindings or a running app.

```sh
agentmeter-coordinator reconcile --json --request - < outcomes.json
# Review each result against the same input before authorizing changes.
agentmeter-coordinator reconcile --json --request - --apply < outcomes.json
agentmeter-coordinator reservations --json
```

Send one JSON object containing `outcomesVersion` 1 and an `outcomes` array
of 1–512 reports, up to 131,072 bytes total. Each report has exactly three
fields. Use a case-sensitive workload `jobId` (1–64 ASCII letters, digits,
hyphens or underscores, starting with a letter or digit), the exact uppercase
UUID `reservationId` and an `outcome` of `completed`, `cancelled`, `running`,
`interrupted` or `unknown`. Use literal ASCII without escapes, duplicate keys,
nulls or trailing commas. Malformed input rejects the entire request before
locking. Exit 1 covers `invalid_arguments`, `invalid_outcomes` and
`outcomes_too_large`. Exit 5 indicates `unsupported_outcomes_version`.

On success, `results` has one status per report in input order. For example,
if all three pairs in the sample match current holds, the preview returns

```json
{"coordinatorVersion":1,"dryRun":true,"results":["would_release","would_release","interrupted"],"releasedCount":0}
```

| Result | Meaning |
| --- | --- |
| `would_release` / `released` | An exact match with a confirmed `completed` or `cancelled` outcome, in preview / apply respectively. |
| `running`, `interrupted`, `unknown` | The reported state leaves the matching reservation in place. |
| `duplicate` | A repeat of the same outcome for the same active pair. Only the first counts. |
| `conflict` | Different outcomes for one active pair. Every report for that pair is withheld, in any order. |
| `mismatch` | At least one ID is active, but the pair does not match. |
| `not_found` | Neither ID is active. This can happen on replay. The ledger keeps no outcome history. |

Apply returns `dryRun: false` and the actual number removed in `releasedCount`.
An exit code of zero can mean no releases. Unreported holds remain active.
Preview neither creates files nor reserves the result. Apply reads the latest
rows, so its result can differ from preview. If the response is lost, inspect
current holds and retry only with the original pairs. Never infer completion
from an expired recommendation.

## View local reservations

Open **Usage Details** (⌘D) to see occupied slots across all pools and the sum
of their metered cost limits in USD. Included work adds zero to that bound.
Actual charges and activity outside this ledger are separate. The expired
recommendation count is a subset of occupied slots. Check those jobs with the
execution system before releasing anything.

The section refreshes every five seconds while open and disappears when no
holds remain. A busy or unreadable ledger shows an unavailable message until
the next successful read. The app reads aggregates in the background without
creating storage. Job and route details stay out of the view. No reservation
data enters `status.json`.

## Swift integration

`ReservationLedger(directory:clock:)` defaults to
`~/Library/Application Support/AgentMeterCoordinator` and the system clock.
For tests pass a new child path under an existing canonical temporary
directory and a deterministic clock. Construction performs no I/O.
`reservations()` returns all active `ReservationRecord` values in insertion
order. `release(id:)` returns the removed record and needs no usage evidence.

```swift
let created = try ledger.reserve { active, now in
    // Use the validated input. Reload the snapshot and policy and replan with all work.
    let selection = try evaluate(active, now)
    return ReservationProposal(report: selection.report, policy: selection.effectivePolicy,
                               claims: selection.claims, inFlight: selection.outsideWork)
}
```

`evaluate` above is the integrating coordinator's synchronous callback. It
runs once under the exclusive lock after the latest durable rows are read.
Keep it short and local. Never reenter the ledger. Throw to abort. Use fixed
error codes for callback failures, since thrown callback errors propagate.

1. Reload the latest authorized snapshot with `StatusJSON.decode`. Evaluate
   `RecommendationEngine` at the supplied `now`. Verify each route's binding,
   model eligibility and funding controls independently of quota. Build the
   effective `WorkloadPolicy` using v1 rules. Paid work requires both opt-ins
   and the smaller of two positive caps. Never pass an unmerged request policy.
2. Map each active record by its attested `providerId` and `pool` in that
   report. Include it exactly once as planner active work with the stored
   job ID and cost. Resolve unlisted profiles directly against the report
   without creating eligible routes. Include caller-declared active jobs
   too. Reject ambiguous mappings, duplicate IDs, missing costs or an input
   exceeding v1 bounds. Never drop active work to make a request fit.
3. Run `WorkloadPlanner` with the fresh report and applicable defaults.
   Return only approved `recommend` decisions as
   `ReservationClaim(decision:providerId:pool:)` using the selected route's
   attested profile. Use the original in-memory decisions to preserve time
   precision. Pass only additional activity as
   `ReservationInFlight(jobId:providerId:pool:maxCostUSD:)`. An empty claims
   array returns an empty result. The ledger never saves bindings, models,
   reports, prompts, names, external activity or a job history.

Admission resolves aliases again. A changed canonical key is usable only if
the original key's profile and the bound profile still resolve to the same
eligible pool. Missing, split or ambiguous identities block new commitments.
The ledger enforces the smallest active slot limit per current pool, and
the smallest active paid ceiling across wallets, together with the new
policy. It counts exact whole-cent bounds across stored, additional and new
work and compares each wallet total with its fresh account USD balance
without rounding up. A tighter prior ceiling can reject an entire proposed
batch. Replan with the tighter limits. The ceiling covers outstanding work,
not lifetime spend. Enforce actual charges and spending history separately.

## Storage and recovery

The directory must be owned by the current user with mode `0700`. The
regular, single-link files require `0600`. Use local storage without
symlinks. A stable `reservations.lock` allows concurrent shared inspections
and exclusive mutations. A writer waiting for current readers to finish
holds a lock on the private directory to defer new readers. Commands wait
up to three seconds for locks. The app skips contended reads immediately.
Process exit drops the lock. Keep this file in place. Its initialization
marker guards against accidental loss of an established data file.

`reservations.json` holds at most 512 active records and 512 KiB. Version 1
uses canonical JSON with a checksum to detect accidental corruption. It
does not authenticate edits by the same user. The writer syncs a private
`.reservations.pending`, checks the clock again against the earliest
evidence deadline, then atomically renames it and syncs the directory.
After interruption only the committed file counts. A later mutation discards
an abandoned private staging file. Never promote a staging file manually.

Use `ReservationError.rawValue` for stable error codes. On
`reservation_busy`, retry with a fresh evaluation. On
`reservation_commit_unconfirmed`, inspect before further action. On
`reservation_corrupt` or `reservation_unsafe_storage`, stop admissions and
reconcile all outstanding work before restoring trusted state. The ledger
does not repair permissions, discard unreadable rows or infer completion.
