# Coordinator retry guidance

The coordinator's JSON preview and reservation output can carry `retryGuidance`
alongside the v1 workload plan. Use each route's guidance with its original
`decisions[].blocked[].reasonCodes`. A caller still needs a new plan and all
required execution authority before starting work.

```json
{
  "retryGuidance": {
    "j1": {
      "build": {
        "actions": ["check_usage_after_reset"],
        "recheckAfter": "2027-01-15T08:15:00Z"
      },
      "review": { "actions": ["wait_for_slot"] },
      "metered": { "actions": ["obtain_authorization"] }
    }
  }
}
```

The outer keys are deferred job IDs. Each job maps its blocked route IDs to
guidance. `actions` is a deduplicated list of stable codes in lexical order.
Interpret them together for a route. Different routes are separate options
and can have different triggers. The field is `{}` when there are no deferred
jobs. A deferred job with no reported blocked candidates has an empty route
object. The original plan and raw `agentmeter` v1 JSON are unchanged.

| Action | When to re-evaluate |
| --- | --- |
| `wait_for_slot` | For `pool_slots_full`, wait for capacity in that shared pool. For `total_slots_full`, completion in any pool can help. Release confirmed terminal holds, update outside work and replan when capacity is available. Neither reason supplies a retry time. |
| `check_usage_after_reset` | At or after `recheckAfter`, seek a fresh observation and replan with measurements from after the applicable resets. |
| `refresh_usage` | Fresh, usable evidence is available. This covers stale or missing observations, identity observations needing renewal, incomplete or malformed windows, a passed reset, and quota blocks with unreliable reset timing. |
| `fix_binding` | The operator verifies or corrects the worker's provider profile, pool or binding and resolves any ambiguity. |
| `choose_supported_route` | A compatible provider, model and pool are available. Verify suitability before rebuilding the eligible route list. |
| `obtain_authorization` | Both explicit metered opt-ins and positive caps are in place. |
| `set_cost_bound` | A valid explicit cost bound is supplied. |
| `review_budget` | Active commitments change or an explicitly authorized budget revision can cover the job. |
| `verify_funds` | A fresh, unambiguous remaining account USD observation and the outstanding commitments support the bound. Key caps, past spend and provider credits cannot supply funds. |
| `review_policy` | A valid reserve policy can admit the route. A strict 100% reserve cannot be cleared by a reset. |
| `review_blocker` | A caller or operator understands and resolves the unrecognized or unsupported condition. Leave the route deferred in the meantime. |

## Reset timing and retry limits

`recheckAfter` is optional. The coordinator encodes it as an ISO 8601 UTC time
with whole-second precision, rounded up. It is available only for a route
whose known blockers are included quota windows with fresh, complete,
consistent observations and future resets. Every applicable window must pass
the effective reserve. If a short window is exhausted and a weekly window
is at or below reserve, the hint uses the later of their reset times. A
healthy window's reset, observation expiry, wallet balance or usage projection
does not supply a time. A reset date passing never establishes recovery.

Use events from the active ledger, fresh usage or operator changes to trigger
re-evaluation. Coalesce overlapping changes into a single batch replan. For
each continuously deferred job and route, allow at most one automatic timed
check, including when that check produces no fresh observations. If the route
is still blocked, wait for a relevant state change or operator intervention.
Keep the timed check consumed across repeated equivalent deferrals and do not
reschedule it from a new date alone. Untimed actions have no polling interval.
Each re-evaluation must use current bindings, eligible routes, usage, policy
and active commitments. Guide scheduling with the result of the new plan.

## Swift API

```swift
import AgentMeterCoordinatorKit
import AgentMeterStatusKit

let retryGuidance: RetryGuidance.ByJob = RetryGuidance.evaluate(
    plan: plan, report: report, policy: effectivePolicy
)
```

`RetryGuidance.ByJob` is `[String: [String: RetryRouteGuidance]]`.
`RetryRouteGuidance` is `Codable`, `Equatable` and `Sendable`, with
`actions: [RetryAction]` and `recheckAfter: Date?`. Encode using
`StatusJSON.makeEncoder()` with the rest of the coordinator response.

Pass the `RecommendationReport` from the same evaluation and the validated,
effective `WorkloadPolicy` used for the plan after request overrides and local
policy are combined. Give the function the final blocked candidates for the
companion response, including any model exclusions the companion adds.
An exhausted subscription can retain trustworthy windows in `report.excluded`.
An excluded row with `missing_reset` maps to `refresh_usage` without a
predicted time. Check Antigravity's `/usage` and refresh AgentMeter. Ambiguous or expired evidence and
unexpected reasons cannot supply a timer. The function makes no refresh,
reservation or execution request.
