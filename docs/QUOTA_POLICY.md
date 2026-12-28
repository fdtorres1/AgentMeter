# Protect interactive quota and prefer upcoming resets

Pass `--quota-policy FILE` to the [coordinator](COORDINATOR.md) on **each**
`plan` and authorized `reserve` call. Without this flag the existing ordering,
reserve and JSON output stay unchanged. The policy is local to the call.
Other callers must supply it too. No policy is saved in the app or ledger.

## Protect 20% on the primary account

Save [quota-policy.json](coordinator/quota-policy.json) alongside the verified
routes. This example protects the primary Codex pool and favors included
headroom whose limiting windows reset within an hour.

```json
{
  "quotaPolicyVersion": 1,
  "burnBeforeResetMinutes": 60,
  "reserves": [
    {"providerId": "codex", "pool": "shared", "minimumRemainingPercent": 20}
  ]
}
```

```sh
agentmeter-coordinator plan --json --bindings bindings.json \
  --quota-policy quota-policy.json --request - < request.json
agentmeter-coordinator plan --json --preferences routing-preferences.json \
  --quota-policy quota-policy.json --request - < queue.json
```

For a job allowed on both Codex and Claude Sonnet, assume fresh readings,
open slots and a 10% workload reserve.

| Pool | Short window | Weekly window | Effective reserve | Usable margin |
| --- | --- | --- | --- | --- |
| Codex primary | 90% left, resets in 1 min | 25% left, resets in 83 min 20 s | 20% | 5 points |
| Claude shared | 45% left, resets in 30 min | 95% left, resets in 83 min 20 s | 10% | 35 points |

The usual earliest-reset order chooses Codex. Burn mode chooses Claude.
The Codex short reset leaves the weekly limit in place. If either Codex
window is at 20% or less, all routes sharing that pool are blocked. A 25%
workload floor would block Codex too. This is an admission check. A job
can still consume more than the margin, and unrelated use can change it.
Percentages cannot predict tokens, job counts or future usage.

Review the final plan and targets. Only with permission to create local
[holds](COORDINATOR_RESERVATIONS.md), replace `plan` with `reserve` in
either command. The helper rechecks the policy and observations under the
writer lock. Neither command dispatches work, changes accounts or spends.
Run `swift test --filter QuotaPolicyTests` for the synthetic examples.

## Policy v1

Use one regular file of at most 32,768 bytes. Final symlinks are rejected.
Use literal ASCII identifiers, unique known keys and ordinary decimal
numbers up to 16 characters. Escapes, exponents, nulls and trailing commas
are invalid. Include only the fields below.

| Field | Rule |
| --- | --- |
| `quotaPolicyVersion` | Required, set to `1`. |
| `reserves` | Required array of up to 128 distinct profile and pool pairs. Use `[]` for burn mode alone. |
| `burnBeforeResetMinutes` | Optional integer from 1 through 1,440. Omit for reserves alone, with at least one reserve. |

Every reserve requires `providerId`, `pool` and `minimumRemainingPercent`
from 0 through 100. Use exact case. Supported pairs are `codex` or
`codex:<uuid>` with `shared`, `claude` with `shared`, and `antigravity` with
`gemini` or `thirdParty`. Wallets and credits cannot be protected here.

The coordinator resolves each protected profile against the full fresh
report, even when the queue lists only an alternate profile. All verified
aliases use the highest declared floor for their pool or the effective
[workload minimum](WORKLOAD_PLANNING.md#preferences), whichever is higher.
Every applicable window must be strictly above that floor. A 100% floor
blocks all new jobs on the pool. Active work continues to count. Fresh
exhaustion is a usable observation for [retry guidance](RETRY_GUIDANCE.md).
A missing or unverifiable protected mapping stops the batch. With
`--wait-for-fresh`, stale observations can be renewed during the usual
bounded wait. The coordinator rereads the policy after waiting.

## Ordering and evidence

Reserves alone retain the workload ordering. A horizon replaces
`prioritizeExpiringQuota` for included options, even if it was false.

1. Take the lowest remaining percentage across all applicable windows.
   Subtract the effective floor and clamp the usable margin at zero.
2. Find the latest reset among the windows tied for that minimum. An earlier
   reset cannot remove every current limiting window. Use the observed dates
   only. The earliest reset still bounds the lifetime of the advice.
3. Prefer usable pools whose limiting reset falls within the horizon,
   including the endpoint. Rank larger margins first, then earlier limiting
   resets. Exact ties retain the job's route order. All other usable pools
   follow in that same input order.

The usual task allowlists, priority, shared slot limits, active holds and
matching rules still apply. Matching may move an assignment to fit another
job. Paid positions and [authorization checks](WORKLOAD_PLANNING.md#paid-work)
are unchanged. A policy file cannot enable paid work or set a budget.

With the flag, the coordinator adds `quotaPolicy` alongside `plan`. It has
`quotaPolicyVersion`, the optional `burnBeforeResetMinutes` and `pools`.
Join by `poolKey` to decisions, blocked routes and plan evidence. Each
measured included pool in the route list appears once, including exhausted
pools. Stale and unverified routes retain their usual blockers.

| Pool field | Meaning |
| --- | --- |
| `reservePercent` | Highest explicit pool floor, omitted if none. |
| `minimumRemainingPercent` | Effective floor after applying the workload minimum. |
| `usableHeadroomPercent` | Margin in percentage points above the floor. |
| `limitingResetAt` | Latest reset of the tightest windows in UTC. |
| `burnRank` | Optional preference among in-horizon pools before job and slot checks. Starts at 1 and ties share a rank. |
| `reasonCodes` | Optional `pool_reserve` marker plus one of `within_horizon`, `outside_horizon`, `above_reserve`, `below_reserve` or `exhausted`. |

Use the final decision and its exclusive `validUntil` for each job. A rank
alone grants no authority. After a reset, seek fresh observations and replan.

The usual coordinator error envelope reports `invalid_quota_policy`,
`quota_policy_too_large` or `quota_policy_unreadable` on exit 1,
`quota_policy_pool_unavailable` on exit 2 and
`unsupported_quota_policy_version` on exit 5. Resolve the cause before
retrying. Keep the requested protections in place.
