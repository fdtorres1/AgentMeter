# Quota recommendations

`agentmeter recommend` prints a compact table of eligible included pools,
metered observations and exclusions. Scripts can request JSON.

```sh
agentmeter recommend --json
```

The command reads the current local usage snapshot published with
**Enable agent & CLI access** in AgentMeter Settings → General. It does no
refresh, network request, sign-in, worker launch, account switch or write.
To request an update, call `agentmeter refresh --wait 15` separately and rerun
the recommendation. The existing [status command](AGENT_INTERFACE.md) still
provides the detailed usage snapshot.

To distribute a queue across authorized workers, use the separate
[workload planning contract](WORKLOAD_PLANNING.md). The plain ranking
shows all eligible included pools before applying batch reserves and slots.

## JSON contract

The independently versioned [recommendation schema](schemas/recommendation.schema.json)
describes both success and error JSON. Timestamps are ISO 8601 UTC. Optional
observations are omitted when unavailable. A numeric zero is an observation.

| Field | Meaning |
| --- | --- |
| `recommendationVersion` | Output contract version, currently `1` |
| `evaluatedAt` | Time eligibility was evaluated |
| `generatedAt` | Snapshot write time |
| `advisory` | Always `true` |
| `decision` | `recommend` when ranked included pools exist, or `defer` |
| `ranked` | Eligible included pools, ordered by earliest reset and then by representative profile and pool |
| `metered` | Observed metered funding candidates |
| `excluded` | Candidates with insufficient, unusable or unsupported evidence |

Each row identifies a quota or funding pool with an opaque `poolKey` such as
`codex/shared`, `antigravity/thirdParty` or `openrouter/wallet`. Use
`providerId` for the representative profile, `providerIds` for all listed
aliases, and `pool` for the provider-specific allowance. Profiles grouped in
the same row share the decision about that allowance. For a usable row,
`measuredAt` is the measurement time and `validUntil` is the deadline for
reusing the evidence. A recent snapshot write cannot renew an older
measurement. Require new evidence after its expiry or a passed reset.

`windows` contains applicable limits with codes `5h`, `weekly` or `30d`,
each with a remaining percentage and reset time. `limitingWindow` names
the window with the least remaining capacity by percentage, and the row's
`remainingPercent` refers to that window. `earliestResetAt` gives the next
observed reset and may refer to a different window. Pace and projections,
when present, are estimates from the snapshot. A projected end percentage
describes forecast usage by reset. Headroom percentages do not translate
into common tokens, slots or job counts across providers.

`funding` is `included`, `metered` or `unsupported`. The supported included
pools are `shared` for Codex and Claude Code and `gemini` and `thirdParty`
for Antigravity. The `wallet` pool describes API funding observations.
`resources` reports observations in their own `kind`, `unit` and `scope`,
with measurement and expiry when known. The engine reports account-scoped
`remaining` resources in `USD`, `codex_credit` or
`antigravity_ai_premium_credit`, and can report `unlimited` Codex credits
with the amount omitted. Treat monetary balances, scope-specific spending
limits, historical spend and provider credits as separate evidence.

Use `reasonCodes` for programmatic checks. Codes use lower snake case and
may gain new values. When a code or mapping is unfamiliar, use the report's
eligibility classification and defer any action that requires interpreting
the unfamiliar evidence.

| Reason code | Meaning |
| --- | --- |
| `included_quota` | Included quota evidence supports this row |
| `grouped_profiles` | The engine assessed the allowance across multiple profiles |
| `excludes_opus` | The Claude Code shared quota row omits the Opus-specific allowance |
| `not_ready` | The provider has no ready observation |
| `missing_observation` | The measurement timestamp is missing |
| `future_observation` | The measurement timestamp is after evaluation time |
| `stale_observation` | The observation is marked stale or is at least five minutes old |
| `future_snapshot` | The snapshot write time is after evaluation time |
| `duplicate_provider` | Multiple snapshot entries use the same provider profile ID |
| `unverified_identity` | Codex identity evidence is missing, expired or invalid |
| `conflicting_observations` | Equally recent readings for a grouped allowance disagree |
| `unsupported_provider` | The provider has no supported quota or wallet mapping |
| `unsupported_usage` | The provider data uses an unsupported usage format for this quota pool |
| `unsupported_pool` | A window has missing or unrecognized pool metadata |
| `invalid_window` | A window has invalid usage, duration or reset data |
| `missing_reset` | Antigravity reported both quota windows but omitted at least one reset time or supplied a nonpositive reset timestamp |
| `incomplete_windows` | The applicable windows are incomplete or have an unsupported combination |
| `reset_passed` | The observed reset has passed and a new measurement is required |
| `exhausted` | At least one applicable window has no remaining headroom |
| `metered_balance` | A fresh positive account balance was observed |
| `empty_balance` | A fresh account balance is zero |
| `key_cap` | The reading is scoped to an API key's spending cap |
| `spend_only` | The reading reports historical spending |
| `unsupported_balance` | A balance is missing or has an unsupported amount, currency or scope |

The CLI rejects unsupported snapshot versions before evaluation and returns
`snapshot_unsupported`. Direct engine callers may see `unsupported_schema`
as an exclusion reason.

The report uses machine identifiers and excludes account emails, account
labels, file paths, provider error messages, credentials and session data.

An Antigravity pool with `missing_reset` is excluded from recommendations
and workload assignments. The app and status snapshot still show reported
utilization, including 0% used. Check `/usage` in Antigravity, refresh
AgentMeter and evaluate again. A fresh pair with valid future resets is
evaluated normally. Gemini and Claude & GPT are separate Antigravity pools.
Older snapshots that lack both the duration and reset time need a fresh
observation to distinguish a missing reset from an invalid window.

## Exit behavior

Success writes one report to stdout. With `--json`, failures write one
versioned error envelope to stderr and leave stdout empty. Branch on
`error.code` in automation. The message is for people. Human mode prints a short error
on stderr.

| Exit | Error code | Meaning |
| --- | --- | --- |
| 0 | | Valid recommendation or defer |
| 1 | `invalid_arguments` | Invalid command arguments |
| 2 | `snapshot_missing` | No saved snapshot; check whether agent access is enabled |
| 2 | `snapshot_unreadable` | Snapshot could not be read |
| 2 | `snapshot_invalid` | Snapshot could not be decoded as the current schema |
| 2 | `recommendation_unavailable` | Report could not be produced |
| 5 | `snapshot_unsupported` | Snapshot uses a different schema version |

Exit codes 3 and 4 still belong to `refresh` for an app that is not running
or a wait timeout. A missing CLI is reported by the shell, usually as 127.

## Coordinator use

1. Verify which local worker route uses the returned provider ID and pool.
   Choose only from routes that meet the job's model and permission
   requirements. An unresolved binding calls for defer.
2. Check all relevant windows and expiry. Account for current work against
   every affected allowance. Count grouped profile aliases as one pool and
   claim any actual concurrency slot in your own coordinator before launch.
3. Reassess when evidence expires or commitments change. A valid defer can
   carry exclusions and funding observations. A metered balance or an
   included allowance does not establish whether automatic overages are
   blocked. Confirm the route's funding terms and enforce authorized
   spending limits in the execution system.

## Synthetic examples

- [Ranked recommendation with an alias, a wallet and an exclusion](examples/recommendation.json)
- [Valid defer](examples/recommendation-defer.json)
- [Missing snapshot error](examples/recommendation-error.json)
