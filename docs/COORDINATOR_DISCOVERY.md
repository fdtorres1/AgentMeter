# Discover the installed coordinator offline

Use the coordinator beside the read-only `agentmeter` helper. These commands
work with the app stopped and agent access disabled. They never read stdin,
settings, usage, credentials or the ledger, or make a network request.

```sh
helper=/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator
"$helper" capabilities --json
"$helper" schema capabilities
"$helper" schema planning-response
"$helper" schema error
```

Require `capabilitiesVersion` and `coordinatorVersion` 1. The installed
`cliVersion` comes from the containing AgentMeter bundle, or is `dev` for
an unbundled build. Use each exact, case-sensitive name from `schemas` for
both `schema NAME` and `schemaVersions[NAME]`. Each export is a standalone
Draft 2020-12 JSON Schema including its final newline. The dialect URI
identifies the standard. No remote reference resolution is necessary.
All exports in this edition are version 1. This includes the supported
shape of the unversioned T3 export. Do not add a version field to it.

## Read a form

Split a `commands` key on spaces to get the command prefix. Append one
form's `args` and zero or more of its `optional` groups. Substitute each
placeholder as one argument. Flags may move with their values after the
prefix. Never repeat flags. `<file>` is a nonempty path without a leading
dash. For `--catalog -` and `--request -`, send one document and close
stdin. The `files` map identifies the schema for each file flag you use.
The special `mcp-stdio` input and output mark a [streaming protocol](MCP.md).
For that form keep stdin open and exchange one message per line.

| Command | JSON inputs by schema | stdout | Effect |
| --- | --- | --- | --- |
| `capabilities --json` | None | `capabilities` | Offline |
| `schema NAME` | None | JSON Schema | Offline |
| `mcp` | MCP messages | MCP messages | Discover tools and read quota |
| `mcp --preferences FILE [--quota-policy FILE]` | MCP messages, `routing-preferences`, optional `quota-policy` | MCP messages | Also preview queues with holds |
| `--help`, `-h`, `--version`, `-V` | None | Text | Offline |
| `routes discover --catalog FILE\|- --json` | `t3-catalog` | `t3-inventory` | Read export |
| `preferences generate --catalog FILE\|- --verified FILE --json` | `t3-catalog`, `t3-verification` | `routing-preferences` | Read inputs |
| `preferences example` | None | `routing-preferences` | Offline |
| `preferences validate --preferences FILE --json` | `routing-preferences` | `preferences-validation` | Read file |
| `plan --json --bindings FILE --request -` | `bindings`, `workload-request` | `planning-response` | Read snapshot and holds |
| `plan --json --preferences FILE --request -` | `routing-preferences`, `routing-queue` | `planning-response` | Read snapshot and holds |
| `reserve` with either plan form | Same as plan | `planning-response` | Replan and commit selected holds |
| `reservations --json` | None | `reservations-response` | Inspect holds |
| `release --json --id ID` | None, use the original uppercase UUID | `release-response` | Remove one hold |
| `reconcile --json --request -` | `outcomes` | `reconcile-response` | Preview only |
| `reconcile --json --request - --apply` | `outcomes` | `reconcile-response` | Release verified matches |

Both planning commands also accept [`--quota-policy FILE`](QUOTA_POLICY.md)
(schema `quota-policy`) and [`--wait-for-fresh SECONDS`](COORDINATOR.md#waiting-for-fresh-evidence)
independently. Use 1–60 in decimal without signs or leading zeros. Omission
means immediate evaluation. Waiting observes local updates only. Timeout
returns the ordinary evaluation or failure. There is no coordinator refresh
request. A separately authorized `agentmeter refresh` belongs to the
[read-only CLI contract](AGENT_INTERFACE.md).

Check `readOnly`, `ledger`, `requiresSnapshot` and any `dryRun` on the
**selected form** before invoking it. Only `reserve`, `release` and
`reconcile` with `--apply` can write. They require authorization. No form
dispatches work or spends money. Plan, reserve and MCP tool calls read a
snapshot (`snapshotSchemaVersion` 1). Neither the private ledger nor the
app-managed snapshot is a caller-supplied CLI file.

MCP startup and tool discovery need no snapshot. Check the selected form's
`tools` for per-call requirements. Both forms list the same tools.
Without verified preferences, preview returns `preferences_required`.
After startup MCP reports errors in protocol messages on stdout. The
following exit and response conventions cover ordinary single commands
and launch argument errors.

On exit 0 use stdout. Validate against the indicated schema and compare
`dryRun` to the form when present. A planning response includes a
`workload-response` in `plan`. A reserve response must include
`reservations`, even if empty. Expect `quotaPolicy` exactly when requested.
The related `recommendation` schema describes the separate `agentmeter
recommend --json` command. The coordinator shares its three existing schema
documents unchanged.

On failure stdout is empty. Validate stderr against `error`, for example
`{"coordinatorVersion":1,"error":{"code":"invalid_arguments"}}`.
Match `error.code` to `errorExitCodes`. Exit 1 covers arguments, inputs and
conflicts, 2 covers unavailable evidence or ledger failures, and 5 covers
unsupported versions. Unknown schema names, paths and extra discovery flags
exit 1 without echoing input. If discovery is missing or inconsistent, stop.
After an uncertain write inspect holds before retrying.

## Example integration

This Python example checks a form and obtains its schemas without invoking
the operation. Supply the returned documents to a local Draft 2020-12
validator with date-time checking enabled.

```python
import json
import subprocess

helper = "/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator"

def discover(*args):
    return json.loads(subprocess.check_output([helper, *args], stdin=subprocess.DEVNULL))

info = discover("capabilities", "--json")
if info["capabilitiesVersion"] != 1 or info["coordinatorVersion"] != 1:
    raise SystemExit("Unsupported coordinator")
form = next(f for f in info["commands"]["plan"]
            if f["readOnly"] and f["dryRun"] and f["stdin"] == "routing-queue")
names = {form["stdin"], form["stdout"], *form["files"].values(), "error"}
if any(info["schemaVersions"].get(name) != 1 for name in names):
    raise SystemExit("Unsupported schema")
schemas = {name: discover("schema", name) for name in sorted(names)}
```

Try the synthetic [preferences](coordinator/routing-preferences.json),
[queue](coordinator/routing-queue.json) and [policy](coordinator/quota-policy.json).
For a complete synthetic run use the tests below. Never copy the example
snapshot or outcomes into a real deployment.

## Checks beyond JSON Schema

- `workloadLimits.maxConcurrentTotal` advertises support for a Settings-only
  total worker limit up to 64. Older helpers can omit it. Never put this
  field in a request, routing queue or quota policy.
- Enforce `limits` and `workloadLimits` on raw UTF-8, including whitespace.
  Require regular files with no final symlink, unique keys and no trailing
  commas. Except for the [T3 catalog](T3_ROUTE_DISCOVERY.md), use literal
  ASCII strings up to 128 bytes without escapes, plain decimals up to 16
  bytes, no nulls and at most four nested containers. The catalog allows
  Unicode, ignored metadata and 32 containers deep, with 4,096 models total.
- Check unique identifiers, profile and pool consistency, verified selectors,
  task allowlists and every cross-reference. Enforce the expanded queue byte
  and 8,192 eligibility limits. Validate exact cents. Confirm identity,
  model, current availability, funding and execution authority separately.
- Check fresh observations, aliases, aggregate slot and budget bounds and the
  exclusive deadline. Join targets by job and route. Read [retry guidance](RETRY_GUIDANCE.md)
  only for the matching deferred jobs. Expiry cannot release a hold.
- Verify execution outcomes against original IDs outside AgentMeter. Match
  results in input order and count actual releases. The [ledger](COORDINATOR_RESERVATIONS.md)
  checks ownership, permissions, integrity and concurrent state under lock.

## Maintain and verify

Edit [coordinator schemas](coordinator/schemas) and the [agent guide](agent-skill/SKILL.md),
then run `python3 scripts/embed-cli-docs.py`. The capabilities schema's
`const` fields define the fixed manifest. Tests compare the actual limits
and embedded bytes. No build step loads documents from the checkout.

```sh
swift test --filter CoordinatorDiscoveryTests
# Optional with locally available Node, Ajv 8 and ajv-formats
AGENTMETER_SCHEMA_CHECK=1 swift test --filter CoordinatorDiscoveryTests
node scripts/check-coordinator-schemas.cjs --helper "$helper"
```

The optional Swift test validates synthetic command responses from isolated
ledgers plus the test-built executable. The standalone `--helper` check uses
only discovery, version and synthetic route and preference inputs. It holds
stdin open and compares every schema byte against this checkout. Use the
matching app build. Neither check installs packages or contacts a service.
