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

Check `validUntil` again before launch. On expiry, stop and replan with fresh
evidence. **A deadline never releases a slot or money.** Release only after
confirming the job finished, was cancelled, or never started. If the process
died or its acknowledgement was lost, inspect the ledger and reconcile the
job ID with the execution system before retrying. Never assume an interrupted
call failed. A release does not cancel a worker or refund any charges.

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
symlinks. A stable `reservations.lock` serializes evaluation, inspection,
release and replacement, with up to three seconds of lock contention.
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
