# Discover T3 routes from an export

## Set up routes in AgentMeter

Open **Settings → General → Set Up T3 Routing…**. This optional window
works with agent access off. It never connects to T3, signs in, launches
work or enables spending.

1. Choose **Copy Request for T3**. Paste the request into the T3 Code thread
   that will assign work. The request asks your agent to save a private JSON
   file and tell you where it is. AgentMeter copies only the instructions.
   To prepare the file yourself, save the `structuredContent` object from
   `orchestrator_capabilities` in that environment. Exclude the outer response,
   chat transcript, prompts and credentials.
2. Choose **Open T3 Catalog…** (⌘O). Filter by worker or model. Check
   omissions and unavailable rows before proceeding. A duplicate invalidates
   the export. A successful new import clears the current draft.
3. Select an available model and choose **Add Route**. Independently check
   the worker's login, funding and model permissions. Choose the corresponding
   local profile, funding and pool. Changing profile or funding affects every
   model on that worker. Two routes can draw on one allowance, including
   aliases of the same account.
4. Check each permitted task or add a custom opaque task ID. Confirm the
   mapping and tasks for each route. Choose **Preview and Order…** (⌘Return)
   and use the up and down buttons to set alternatives separately for each task.
   With keyboard navigation enabled, use Tab, arrow keys and Space. VoiceOver
   announces confirmation, validation and changes of position.
5. Choose **Save Preferences…** (⌘S) and select a private local destination.
   Use **Copy File Path** or **Show in Finder**. Supply that same file to
   `agentmeter-coordinator preferences validate --preferences FILE --json`
   or open it in **Usage Details → Preview T3 Routing…** for a
   [queue preview](ROUTING_PREFERENCES.md#preview-routes-in-usage-details). Planning requires separate
   usage access. Saving only writes the validated preferences, including the
   exact worker and model IDs, opaque route IDs, profile IDs, pools and task
   lists. It stores no export, account labels or confirmation history.

To edit a generated file, open a current catalog and choose **Reopen
Preferences…** (⇧⌘O). This replaces the draft after validation. Funding
and confirmations start blank. Recheck the login and billing even when all
IDs match. A different context, missing profile, unavailable route or custom
route ID can prevent reopening. In that case start a fresh draft. Save under
a different name if earlier jobs are active. Canceling the save or failing
validation leaves the previous file intact. Only regular, single-link, owned
preferences files can be replaced.

### Synthetic walkthrough

Open [the sample export](coordinator/t3-capabilities.json). Expect a partial
catalog, four available pairs, an unsupported automatic alias, an empty worker
and blocked child or cross-provider tasks. The following choices reproduce
[the sample verification](coordinator/t3-verified.json) using the test's
injected profiles. No account changes are necessary to run the test.

| Worker | Model | Included profile and pool | Tasks |
| --- | --- | --- | --- |
| `codex-main:1` | `demo-coding-model` | Codex, Shared | coding, review |
| `codex-alt.2` | `demo-coding-model` | Codex — Demo, Shared | coding |
| `codex-main:1` | `vendor/demo.dev:1` | Codex, Shared | review |
| `antigravity_antigravity_main` | `gemini-demo-research-model` | Antigravity, Gemini | research |

Keep the main worker first for coding. Move `vendor/demo.dev:1` first for
review. The synthetic alternate profile exists only in the test. For a manual
trial without an extra profile, omit the second route. Never use sample
bindings for real work.

Run `swift test --filter T3SetupTests` for the complete synthetic walkthrough.
Set `AGENTMETER_122_RENDER_DIR` to an existing private temporary directory to
retain `setup-preferences.json` and the four offscreen screenshots there.
The test compares the saved bytes with the coordinator's generation result.

## Use the command line

Save the `structuredContent` object from T3's `orchestrator_capabilities`
response for the intended environment. Save the object itself as JSON. Run
the helper from AgentMeter's `Contents/Helpers` directory or put that
directory on your `PATH`.

```sh
agentmeter-coordinator routes discover --catalog catalog.json --json
agentmeter-coordinator preferences generate --catalog catalog.json --verified verified.json --json > preferences.json
```

Both commands also accept `--catalog -` and read one export through EOF on
stdin. `--verified` takes a file. Both commands print JSON to stdout. The
redirection above is how you save the generated preferences. The helper does
no network I/O and reads only the input you supply.

## Read the inventory

The inventory has `coordinatorVersion: 1`, `inventoryVersion: 1`, `partial`
and `instances`. Each instance has its exact `instanceId`, `instanceSelector`,
`status` and `models`. Each model row has its exact `model`, `selector` and
`status`. Treat `candidate` as potential T3 availability. It grants no quota,
funding or dispatch authority.

- `partial` is true when any instance lists zero models or reports a positive
  `omittedModels` count, or the export has no instances. Each instance includes
  its own `partial` flag and the omitted count when supplied. Generation checks
  only pairs present in the export. Omitted entries require another export.
- `child_task_unavailable` means T3 disallows child tasks on the instance.
  `cross_provider_unavailable` means the instance differs from the inherited
  instance and T3 disallows cross-provider children. Two instances of the
  same driver are distinct. `inherited_instance_unknown` means the inherited
  instance is null and cross-provider children are unavailable.
- `unsupported_instance_id` and `unsupported_model_id` identify values
  outside the coordinator's identifier rules, including dynamic aliases
  such as `auto`. Unrepresentable IDs and their selectors are omitted from
  output. Duplicate instance IDs or duplicate model IDs within one instance
  make the entire export ambiguous. The same model on different instances
  produces distinct entries.

The helper uses the child capability flags for the export's context. Other
metadata, including labels, constraints, options and thread IDs, stays out
of the inventory. Verify independently that any required options, model
permissions and runtime constraints are suitable for the task.

## Confirm the mapping

Use [the example verification file](coordinator/t3-verified.json) as a
template. Keep verification files local and use only the identifiers below.

1. Under `profiles`, put one declaration per selected `instanceSelector`.
   In the intended T3 environment, verify the actual signed-in account or
   funded wallet used by that instance. Set `providerId` to the corresponding
   AgentMeter profile from `agentmeter recommend --json`, such as `codex` or
   `codex:<uuid>`. Explicitly set `funding` to `included` for a subscription
   allowance or `metered` for a supported account wallet. Model IDs and
   driver names supply no account or funding evidence.
2. Under `routes`, list each verified `selector` once. Give the route a local
   `alias`, such as `build`, and enter the verified `pool` for that exact model
   and profile. The existing [binding scope checks](COORDINATOR.md#binding-rules)
   apply. For example, Claude Opus cannot use the `claude/shared` reading,
   and Antigravity Gemini and third-party models use different pools. Metered
   funding requires `wallet` and a supported wallet profile.
3. Under `tasks`, give each `taskType` an ordered `eligibleAliases` list with
   the routes you verified are appropriate for it. A model can be allowed for
   several tasks using the same alias. Each alias, selector, task type and
   profile declaration must be unique within its respective list. Aliases and
   task types use the [routing preference identifier rules](ROUTING_PREFERENCES.md#preferences-v1).
4. Generate from a current export and validate the resulting v1 preferences.
   `preferences generate` checks all declarations against the export and runs
   the regular preferences validator. The output contains only existing
   preference fields, including route IDs and per-task allowlists. Use those
   generated route IDs for queue fields such as `routeCosts` and `inFlight`.

Selectors use exact, case-sensitive IDs and are stable when T3 reorders
providers or models. A model selector also binds to the provider's driver and
the export's inherited instance, runtime mode and interaction mode. Missing or
changed selectors fail generation. Changes to capability flags are checked
again even when a selector stays the same. Generated route IDs also incorporate
the verified profile, funding and pool, so changing a binding cannot reuse a
previous route ID. Local aliases only help author task lists.

An account, billing arrangement or model behind the same identifier can change
without a visible catalog change. The helper cannot authenticate attestations or
confirm the export is current. Reverify the account, funding, pool and task
suitability after changing the T3 environment, login, model or configuration.
Keep old route IDs available for active work until it is settled. A metered
declaration grants no spending permission. Planner consent, explicit cost
bounds and fresh wallet evidence remain required.

## Run the offline example

From the checkout root, use the synthetic export and confirmations to exercise
discovery, drift rejection and validation. The CLI commands need an existing
helper on your `PATH`.

```sh
route_demo_dir=$(mktemp -d)
agentmeter-coordinator routes discover --catalog docs/coordinator/t3-capabilities.json --json
sed 's/demo-coding-model/demo-coding-model-v2/g' docs/coordinator/t3-capabilities.json > "$route_demo_dir/changed.json"
agentmeter-coordinator preferences generate --catalog "$route_demo_dir/changed.json" \
  --verified docs/coordinator/t3-verified.json --json
# Expected exit 1 with t3_selector_mismatch on stderr.
agentmeter-coordinator preferences generate --catalog docs/coordinator/t3-capabilities.json \
  --verified docs/coordinator/t3-verified.json --json > "$route_demo_dir/preferences.json"
agentmeter-coordinator preferences validate --preferences "$route_demo_dir/preferences.json" --json
```

Run `swift test --skip-build --filter T3RouteDiscoveryTests.testOfflineExampleDetectsDriftGeneratesValidPreferencesAndPlans`
with the test bundle built. The test runs the same commands, then feeds the
generated preferences and [queue](coordinator/t3-queue.json) through
`plan` using the [synthetic snapshot](coordinator/status.json), a fixed clock
and a temporary ledger path. Job `j2` gets `codex-main:1` and
`demo-coding-model`. Job `j1` defers because the shared Codex slot is occupied
and the alternate Codex profile has no reading. Job `j3` defers because the
snapshot has no Antigravity reading.

## Input bounds and failures

The catalog is UTF-8 JSON up to 1 MiB, 256 instances, 4,096 listed models and
32 nested containers. Unicode and nested metadata are accepted within these
bounds. The verification file has `verificationVersion: 1`, one to 128
entries in each of `profiles`, `routes` and `tasks`, and must fit in 512 KiB.
Its keys and strings follow the v1 literal ASCII rules. Every declared
profile must have a selected route. File inputs must be regular files and
cannot be final symlinks.

Failures leave stdout empty and return a fixed JSON error code on stderr.

| Output code | Check |
| --- | --- |
| `t3_catalog_unreadable`, `t3_catalog_too_large`, `invalid_t3_catalog` | Readability, size, bounds and the exported object shape |
| `ambiguous_t3_catalog` | Repeated instance IDs or repeated models within an instance |
| `t3_verification_unreadable`, `t3_verification_too_large`, `invalid_t3_verification` | Readability, size, required fields and unused profile declarations |
| `unsupported_t3_verification_version` | Verification file version. This error exits 5. |
| `t3_selector_mismatch`, `t3_route_unavailable` | A selector is missing or changed, or its pair is unsupported in the supplied context |
| `t3_profile_unverified`, `conflicting_t3_verification`, `t3_funding_mismatch` | Explicit profile, pool and funding declarations and unique aliases and selectors |
| `unknown_t3_route_alias` | Task aliases must reference declared routes |

The existing preference validation errors also apply. Invalid input exits 1.
