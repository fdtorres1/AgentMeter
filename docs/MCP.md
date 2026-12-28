# Local MCP quota and workload previews

Use the signed `agentmeter-coordinator` helper as a local stdio server.
A trusted client launches it and owns its lifetime. It creates no network
listener, login item, background service or client configuration. You can
discover tools without the app running or agent access enabled.

## Connect a client

1. Check `agentmeter-coordinator capabilities --json` for `commands.mcp`.
   The bundled helper works without installing a command on your PATH.
2. To share quota, turn on **Settings → General → Enable agent & CLI
   access** in AgentMeter and wait for the app to publish usage.
3. To preview jobs, [verify and save routing preferences](ROUTING_PREFERENCES.md).
   Confirm each actual worker, model, signed-in profile, funding source,
   pool and task independently. Keep the file private and under your control.
   Give the client opaque task types. Recheck after any account change.
4. Add a local stdio entry using the format your client expects. This
   generic example assumes the app is in Applications. Replace the example
   preferences path with your absolute path. Supply arguments separately.

```json
{
  "mcpServers": {
    "agentmeter": {
      "command": "/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator",
      "args": ["mcp", "--preferences", "/absolute/path/to/routes.json"]
    }
  }
}
```

For ranking only, use `"args": ["mcp"]`. To protect included quota, append
`"--quota-policy", "/absolute/path/to/policy.json"` to the preferences form.
The [policy](QUOTA_POLICY.md) applies to previews in this process. Files
are reread and validated for each preview. Use trusted regular files with
no final symlink. A tool cannot supply or change paths. Do not configure
credentials, a shell, an HTTP bridge or a remote server.

## Call the tools

Use `tools/list` for the two read-only tools and their JSON Schemas (Draft
2020-12). Results contain `structuredContent` and the same JSON in a text
block. Check the RPC error, then `isError`, before consuming advice.

- **`agentmeter_recommend`** takes `{}`. It returns the [included quota
  ranking](RECOMMENDATIONS.md) before reserves, task restrictions or slot
  checks. Look at `decision`, `ranked` and `excluded`. Rows identify the
  provider family and pool, with reasons and available limiting percentage,
  window, earliest reset and exclusive `validUntil` in UTC. Distinct Codex
  allowances can have identical labels. Profiles sharing an allowance are
  grouped by the existing engine. Wallets and credit balances are omitted.
- **`agentmeter_preview`** takes the [v1 routing queue](coordinator/schemas/routing-queue.schema.json)
  directly. For example, use the following arguments with a verified
  `coding` task. Include only work outside the local ledger in `inFlight`.

```json
{"queueVersion":1,"jobs":[{"jobId":"j1","taskType":"coding","priority":1}],"inFlight":[]}
```

Preview uses [the coordinator](COORDINATOR.md) with the same validation,
allowlists, shared pools, holds, outside jobs, total and per-pool limits,
reserves and [funding checks](WORKLOAD_PLANNING.md). A queue can narrow
the approved routes. Paid suggestions require both opt-ins, both positive
caps, explicit cost bounds and sufficient fresh account USD. No call
reserves, releases, dispatches, spends, signs in, contacts providers or
requests a refresh. The preview describes one instant. Other clients can
take the same slots. Never use it as authority to launch work.

`decisions` follow input order. Match zero-based `jobIndex` to `jobs`
and a recommended `routeIndex` to the saved preferences' `routes` array
at evaluation time. Replan if the file, holds or usage change. Each
recommendation includes provider family, pool, funding, expiry and any
maximum cost. `reasonCodes` describe the decision. `blockedReasonCodes`
collect distinct route blockers. A deferred job has no target. For example,
a stale measurement yields `defer` with `stale_observation`. Wait for new
evidence. Passing a reset or an advice deadline cannot free a hold.

For a deferred job, `retryGuidance` groups saved route indexes with the
same [retry actions](RETRY_GUIDANCE.md) and optional UTC `recheckAfter`.
Each group represents a separate alternative. For example, the first
route below needs a free slot. The second needs a fresh measurement
after its reset.

```json
[
  {"routeIndexes":[0],"actions":["wait_for_slot"]},
  {"routeIndexes":[1],"actions":["check_usage_after_reset"],"recheckAfter":"2027-01-15T08:15:00Z"}
]
```

Replan on a relevant change. Allow at most one timed check per
continuously deferred job and route. If no time is supplied, wait for
new evidence or operator action. An empty list provides no retry signal.

### Privacy and errors

Use opaque request and job IDs. Never include prompts, credentials, user
names, email addresses or paths. The helper returns the request ID for
correlation. It omits job and route IDs, worker and model names, account
identifiers, ledger entries, raw provider errors and session data. Client
identity is neither logged nor returned. A client may record or forward
tool results to its model. Only connect clients you trust with the
percentages, timing, funding categories and planning decisions.

Tool failures have `isError: true` and an `error` object with a stable
`code` and guidance. For `preferences_required`, restart with verified
preferences. For `snapshot_missing`, check agent access. For
`snapshot_unsupported`, match the app and helper builds. For
`invalid_routing_queue` or `unsupported_routing_queue_version`, check
the schema. For `quota_policy_pool_unavailable` or
`reservation_pool_unavailable`, verify the affected evidence locally.
A readable snapshot can still produce a valid defer. The server never
substitutes a previous result after losing access.

## Transport

Send one UTF-8 JSON-RPC 2.0 object per LF-terminated line. No batches,
embedded line breaks, duplicate keys or trailing commas. Each direction
is limited to 1,048,576 bytes per line excluding LF. Requests allow up to
32 nested containers. Routing queues still have the CLI's 524,288-byte
limit and [stricter lexical and expansion limits](COORDINATOR_DISCOVERY.md#checks-beyond-json-schema).
Use signed integer IDs or 1–128 ASCII letters, digits, dots, colons,
underscores or hyphens. Use protocol dates in YYYY-MM-DD form. Requests
run serially. Notifications have no reply and cannot interrupt a running
synchronous evaluation. Close stdin to stop. A partial final line is
discarded. A disconnected output pipe ends the process.

For [2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)
send the version and client capabilities in `params._meta` **on every
request**, including discovery. Client info is optional. This example
uses [stdio framing](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio).

```jsonl
{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},"name":"agentmeter_recommend","arguments":{}}}
```

Discovery is optional. It returns `supportedVersions` and capabilities.
Modern results include `resultType: "complete"` and server information
in `result._meta["io.modelcontextprotocol/serverInfo"]`. See the
[base protocol](https://modelcontextprotocol.io/specification/2026-07-28/basic/index)
and [schema](https://modelcontextprotocol.io/specification/2026-07-28/schema).
An unsupported revision returns `-32022` with `data.supported` and
`data.requested`. Missing metadata, invalid parameters and unknown tools
return `-32602`. Unknown methods return `-32601`. Invalid requests and
oversized lines return `-32600`. Malformed JSON returns `-32700`.
After a bad line, send the next complete message on the same stream.

For [2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle)
send `initialize` with `protocolVersion`, `capabilities` and `clientInfo`
(name and version). Check the negotiated legacy version, then send
`notifications/initialized` without an ID before listing or calling tools.
Legacy ping returns an empty result. There is no shutdown RPC.

## Verify and remove

From the matching checkout, run the independent Python client against a
built bundle. It uses real pipes, temporary synthetic data and a macOS
sandbox profile restricting reads of AgentMeter state to that test home.
It requires the system sandbox utility and Python 3. No SDK or account
is needed.

```sh
helper=AgentMeter.app/Contents/Helpers/agentmeter-coordinator
codesign --verify --strict "$helper"
python3 scripts/check-mcp.py "$helper"
```

Remove the server entry from your client and restart it or close its pipe.
Disable **Enable agent & CLI access** to stop sharing the snapshot with all
local helpers. Removing the MCP entry leaves your private preferences,
policies and outstanding holds intact.
