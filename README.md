# AgentMeter

A tiny macOS menu bar app (no Dock icon) that keeps your AI coding usage limits
visible at a glance — Codex/ChatGPT (one or several accounts), Cursor, Claude
Code, Gemini, Antigravity, Claude API spending and token usage, plus pay-as-you-go balances for OpenRouter, DeepSeek, Kimi,
Z.ai, and Venice — with a dropdown showing detailed meters, reset countdowns,
and balances. A read-only CLI helps coding agents choose a quota and plan
work across subscriptions.

This guide describes the current source. See the
[latest public release](https://github.com/fdtorres1/AgentMeter/releases/latest)
for features available in the signed download.

The menu bar shows the most constrained window per enabled provider, e.g.:

```
Cx 5% · CxW 62% · Cu 20% · Cl 40% · OR $8.06
```

<p align="center">
  <img src="Resources/screenshot-dropdown.png" alt="AgentMeter dropdown showing Codex and Cursor usage meters with provider badges, percent-left display, and exact reset times" width="360" />
  <img src="Resources/screenshot-settings.png" alt="AgentMeter Settings window, Providers tab, with per-provider mode, menu bar visibility, and credential status" width="400" />
</p>

For the story behind AgentMeter, read my Field Note: [Building AgentMeter](https://fdtorres.com/writing/building-agentmeter).

## Providers

| Provider | Source | How usage is read |
|----------|--------|-------------------|
| **Codex** (`Cx`, `CxW`, …) | Your own Codex CLI via its app-server protocol; session logs as offline fallback | Live limits, plan, and signed-in email, polled every 5 minutes through a ~1-second `codex app-server` call. **Multiple accounts**: sign in extra Codex homes and each gets its own meter. Optional subscription renewal-date tracking with reminders. See [docs/CODEX_ACCOUNTS.md](docs/CODEX_ACCOUNTS.md). |
| **Cursor** (`Cu`) | `cursor.com/api/usage-summary` | Uses the session token Cursor stores locally; included/auto/API usage + billing reset. Team/enterprise pools supported. |
| **Claude** (`Cl`) | [Claude Code’s saved usage](#claude-code-usage) | Shows the five-hour, weekly and weekly Opus limits when available. Automatic requests to the CLI are optional. |
| **Claude API** (`ClA`) | Anthropic organization Usage & Cost API | Paste an organization reporting key; shows current UTC calendar-month spending and input/output/cache tokens. Prepaid credits are unavailable via the public API; a link opens Console billing. |
| **Gemini** (`Ge`) | Cloud Code quota API | Uses the Gemini CLI OAuth token (`~/.gemini/oauth_creds.json`); Pro/Flash/Flash-Lite daily quotas. |
| **Antigravity** (`Ag`) | Antigravity CLI (`agy`) | Reads Gemini and Claude & GPT five-hour and weekly quotas with `/usage`. A separate `/credits` check reads AI Premium credits when supported. |
| **OpenRouter** (`OR`) | `openrouter.ai/api/v1/credits` + `/api/v1/key` | Connect via OAuth (provisions a dedicated, revocable key) or paste a key; shows account credits when permitted, otherwise the key's limit/remaining balance or current-month spend. |
| **DeepSeek** (`DS`) | `api.deepseek.com/user/balance` | Paste an API key; shows prepaid balance. |
| **Kimi** (`Ki`) | `api.moonshot.ai/v1/users/me/balance` | Paste an API key; shows available balance. |
| **Z.ai** (`Zg`) | `api.z.ai` quota API | GLM Coding Plan only: paste the plan's API key to show time/token quota percentages. Z.ai does not expose standard pay-as-you-go balance via a public API. |
| **Venice** (`Ve`) | Venice billing / key rate-limit APIs | Paste an Inference or Admin API key; shows USD/DIEM balance. Admin keys use the richer billing endpoint, while safer Inference keys use the rate-limits balance fallback. x402 wallet balances are not supported. |

Subscription-style providers show percent-of-limit meters; pay-as-you-go
(API-key) providers show reported balance or spending, since there is no limit
percentage to measure.

### Claude Code usage

AgentMeter reads the usage Claude Code saves on your Mac. By default, AgentMeter
doesn't launch Claude Code or contact Anthropic for subscription limits. If the
numbers are missing or out of date, run [`/usage`](https://code.claude.com/docs/en/commands)
in Claude Code, then click **Refresh** in AgentMeter.

Some versions of Claude Code update this reading on their own. For other
setups, enable **Settings → Providers → Claude → Refresh automatically with
Claude Code**. When a signed-in profile has missing or stale usage, AgentMeter
can ask the installed CLI for an update at most once every five minutes.
The request sends no chat prompt. Claude Code handles its own sign-in and may
access its Keychain item or contact Anthropic. The CLI request is experimental
and may leave the saved reading unchanged. AgentMeter asks the CLI to disable
telemetry, error reporting and software updates for that request. An inherited
`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` setting is respected and can also
prevent the CLI from updating usage.

The **Data as of** time comes from Claude Code. AgentMeter marks readings stale
after five minutes, drops windows that have reset and hides readings older than
24 hours. It only shows usage that matches the active account. The saved usage
format can change and doesn't reliably identify the subscription tier, so
AgentMeter omits the plan badge.

### Claude API setup

In **Settings → Providers → Claude API**, save an organization Admin API key
or an eligible personal/service-account key that is not scoped to a workspace.
AgentMeter stores the key in its own macOS Keychain item and only sends read-only
report requests to Anthropic. Ordinary workspace keys and individual accounts
cannot use the reporting API. These reports cover the organization, not just
requests made with the saved key. Claude Code subscription limits remain in the
separate **Claude** entry.

Spending covers the current calendar month in UTC, excludes Priority Tier
costs, and may lag the Anthropic website. AgentMeter shows the returned report
cutoff and flags when today's totals are not yet fully reported. "Last checked"
means when AgentMeter fetched the report, not how current Anthropic's data is.
Reports are cached for five
minutes during automatic polling. The Refresh button and `agentmeter refresh`
bypass that cache; after an API failure, retries wait one minute. Input tokens
exclude cache reads and cache creation, which have their
own rows. **Prepaid credits are not inferred from spending**: use the billing
link to see the actual credit balance. See Anthropic's
[Usage & Cost API](https://platform.claude.com/docs/en/manage-claude/usage-cost-api)
and [API billing guide](https://support.claude.com/en/articles/8977456-how-do-i-pay-for-my-claude-api-usage).

Each provider can be set to **Auto** (show only if detected on this machine),
**On**, or **Off** in Settings, and shown or hidden in the menu bar
independently. Refresh runs every 30s/1m/5m (configurable); Codex also
refreshes instantly after CLI activity via a file watcher, and the app
refreshes on wake.

The footer shows **Checking usage…** until the current checks finish. If
some providers fail, you can see which ones need attention. **Review** opens
that provider’s settings, **Retry** checks it again subject to its cooldown,
and **Pause** turns it off after confirmation. Use **Resume** in
**Settings → Providers** to turn it back on. Retrying Claude Code reads the
saved usage record. Run `/usage` in Claude Code to update it manually.

Antigravity checks credits in the background after publishing quotas. A zero
balance means the CLI reported zero. **Unavailable** means AgentMeter has
no credit reading to show. Credits are separate from time-based quotas and
cash balances. See the [snapshot fields](docs/AGENT_INTERFACE.md#schema-v1)
for the independent observation time.

## Highlights

- **Reads well before it runs out** — count usage up ("80% used") or down
  ("20% left"), relative or exact reset times (with a remaining duration), and optional notifications when
  a limit window or balance crosses your threshold.
- **Never cries wolf** — if a provider briefly fails to respond, the last
  known numbers stay visible (dimmed, with a "stale since…" note) instead of
  an alarming error in your menu bar.
- **Knows what key you pasted** — AgentMeter detects the key type (for
  example Venice Admin vs. Inference, OpenRouter management vs. standard) and
  explains in plain language what it can do, always recommending the
  least-privileged key that works.
- **Fits your menu bar** — full, compact (most constrained provider only), or
  icon-only styles, with color states at the same thresholds as the meters.
- **Session Context** — choose a Codex or Antigravity profile, including
  T3-managed Antigravity, to see the last request’s size and age. Select
  **Pin session context in the menu bar** in **Settings → Session Context**
  to show the token count. With a reported or configured capacity the pin
  shows a used or remaining percentage. See the [setup guide](docs/SESSION_CONTEXT.md).
- **Accessible** — full VoiceOver support: the menu bar item speaks a
  per-provider summary, meters announce values and severity, and warning
  states show symbols, not just color.
- **Several Codex accounts at once** — personal, work, and legacy
  subscriptions each get their own meter, label, and menu bar code, with
  optional billing-renewal reminders kept strictly separate from usage
  windows. See [docs/CODEX_ACCOUNTS.md](docs/CODEX_ACCOUNTS.md).
- **Stays current** — Sparkle auto-updates from signed, notarized releases.
- **Plan work across subscriptions** — let a coordinator ask which quotas
  are available, see why a route is blocked and [plan a queue of jobs](docs/WORKLOAD_PLANNING.md).
  The CLI uses the same local observations as the menu.
- **Coordinate local workers** — verify T3 routes, protect quota for
  interactive use and prioritize capacity that resets soon. Optionally
  [limit total workers](docs/WORKLOAD_PLANNING.md#limit-total-workers)
  across subscriptions and wallets. This limit is off by default.
- **Preview a queue** — compare assignments and see why a job has to
  wait in **Usage Details**. A compatible agent can also ask for a
  [read-only preview over MCP](docs/MCP.md).
- **Bilingual** — English and Spanish, following your macOS language.

### Before a quota reset

**What to use next** shows up to two usable choices in the menu, ordered
by the earliest reset. Open **Usage Details** to see all eligible choices.
Readings must be less than five minutes old and have a known, future reset.
Codex choices require a recent verified sign-in. Profiles with the same
sign-in are grouped using the newest reading. AgentMeter never switches
accounts or starts work for you.

To see the next reset while the menu is closed, turn on
**Settings → Display → Show next reset**. In Full or Compact mode it
replaces quota numbers when a provider you show in the menu bar qualifies.
You can use it alongside the session context pin. Both options start off.

The menu and Usage Details show which limit resets first and which has
the smaller percentage left. For example, a five-hour reset in 20 minutes
still leaves you subject to a weekly limit with 8% remaining. The percentages
refer to different allowances. AgentMeter checks each Codex account, Claude
Code’s shared limits and the two Antigravity pools separately. A separate
Opus limit is excluded. For a single Codex limit (5 hours, 7 days or 30 days),
guidance appears only near reset or at exhaustion. Readings expire after
five minutes.

In **Settings → Alerts**, you can turn on either reminder independently.
Both start off. One reminds you during the last 30 minutes before a reset
if all applicable limits have room. The other waits for a fresh reading
after an observed exhaustion and its scheduled reset, with room in that
window and any overlapping limit.
Reminders run on refresh and remember previous alerts across restarts.
Codex reset reminders require a recent sign-in check. A session log alone
can still supply the meter.

## Privacy and trust

Session Context is an optional local monitor in Settings. Choose profiles
explicitly to see measured context and cache reuse. Codex may report a
context window for the selected request. Manual capacity is per profile
and takes precedence. Only Antigravity sessions have cache-warmth estimates.
It starts disabled and never exports session data through snapshots or the CLI.
Transcript records can contain conversation text even though only allowlisted
usage metadata is retained. See [setup and limitations](docs/SESSION_CONTEXT.md).

AgentMeter is open source (MIT) so you can verify exactly what it does:

- For Claude Code subscription limits, AgentMeter reads usage and matches
  account IDs in `~/.claude.json` (or `$CLAUDE_CONFIG_DIR/.claude.json` if
  AgentMeter inherits an absolute override). It never reads Claude Code’s
  credentials file or Keychain item, changes its settings or exports its account
  ID. The separate **Claude API** provider uses its own reporting key.
- For Cursor and Gemini, credentials are **read fresh on each
  refresh** from the locations the official CLIs/apps already use. They are
  **never written anywhere** by AgentMeter and never leave your machine except
  as the `Authorization`/`Cookie` header on the request to that provider's own
  API.
- For API-key providers (OpenRouter, DeepSeek, Kimi, Z.ai, Venice), the key you
  provide is stored **only in your macOS Keychain** as an item private to
  AgentMeter, shown masked in Settings, removable with one click, and sent
  only to that provider's own API. We recommend creating a dedicated key named
  "AgentMeter" so you can revoke it independently. OpenRouter can instead be
  connected via OAuth, which provisions its own revocable key without you
  handling one at all.
- For Codex, AgentMeter never touches tokens at all: it launches your own
  `codex` CLI for about a second and asks it over its documented JSON-RPC
  protocol; Codex handles auth and talks to OpenAI itself. Session-log
  parsing remains as a fully offline fallback. AgentMeter never performs
  logins — you sign in extra accounts with `codex login` yourself.
- AgentMeter launches short-lived CLI helpers as needed. The `agentmeter` CLI
  is a read-only client that never sees credentials.
- No analytics, no telemetry, no accounts.

## Requirements

- macOS 14 (Sonoma) or later
- The CLIs/apps you want to monitor, signed in (Codex CLI, Cursor, Claude Code, Gemini CLI)
- For live Codex data: the Codex CLI on your PATH or in `/opt/homebrew/bin`,
  `/usr/local/bin`, or `~/.local/bin` (session logs are used otherwise)

## Install

```bash
brew install --cask fdtorres1/tap/agentmeter
```

Or download the latest `AgentMeter.zip` from
[Releases](https://github.com/fdtorres1/AgentMeter/releases/latest), unzip,
and drag `AgentMeter.app` to `/Applications`. Signed and notarized builds open
without Gatekeeper warnings, and the app keeps itself up to date (Sparkle).

### Build from source

```bash
swift build              # debug build
swift test               # unit tests (live-network tests are opt-in)
scripts/bundle.sh         # builds AgentMeter.app in the repo root
scripts/bundle.sh --install   # also copies it to /Applications
open AgentMeter.app
```

Use the "Launch at Login" toggle in Settings → General to start it automatically.

## Multiple Codex accounts

Sign in another account into its own Codex home, then add it in Settings —
AgentMeter discovers signed-in `~/.codex-*` folders automatically:

```bash
mkdir -p ~/.codex-work && CODEX_HOME=~/.codex-work codex login
```

Each account becomes its own provider (`Codex — work`, menu bar `CxW`) with
independent visibility and alerts. If visible profiles recently reported
the same email, **Settings → Providers → Codex accounts** lets you review
the matches and hide a profile. AgentMeter leaves your sign-ins alone and
asks the Codex CLI for usage without reading the login tokens.
You can also record each subscription's renewal date and billing platform and
get a reminder a few days before. Full guide:
[docs/CODEX_ACCOUNTS.md](docs/CODEX_ACCOUNTS.md).

## Agent & CLI access

In **Settings → General → Command-Line Tools…**, select **Install or Repair
Tools** to set up `agentmeter` and `agentmeter-coordinator`. Settings shows the
status of each tool and can copy a command that runs directly from the app.
See [installation and PATH guidance](docs/AGENT_INTERFACE.md#install-the-command-line-tools).

### Discover what the installed CLI supports

Start a coordinator integration with the [offline commands](docs/AGENT_INTERFACE.md#offline-discovery-for-coordinators).
They work with the app closed and agent access turned off. Each schema
comes from the installed CLI, so it stays in sync with the local planner.

```bash
agentmeter capabilities --json
agentmeter schema recommendation
agentmeter schema workload-request
agentmeter schema workload-response
```

For a batch, check for `capabilitiesVersion` 1 and the argument list
`["--json", "--request", "-"]` in `commands.recommend`. Look up each name
in `schemaVersions` and check `workloadLimits` before submitting the queue.
If your installed version lacks discovery, run `agentmeter --help` to see
its supported commands.

### Read usage and plan work

Turn on **Settings → General → Enable agent & CLI access** and AgentMeter
writes a local snapshot to `~/Library/Application Support/AgentMeter/status.json`.
The bundled CLI reads it without contacting providers or handling credentials.

```bash
agentmeter status          # human-readable table
agentmeter status --json   # detailed versioned snapshot
agentmeter recommend       # available pools, metered balances and exclusions
agentmeter recommend --json
agentmeter recommend --json --request - < workload.json
agentmeter refresh --wait 15
agentmeter doctor          # redacted troubleshooting report
agentmeter skill           # prints the agent skill (see below)
```

Use [`recommend --json`](docs/RECOMMENDATIONS.md) to see which quota resets
soonest, which window has the least left and when the evidence expires.
The report groups likely duplicate accounts and omits account labels, emails
and provider errors. The detailed `status` output can include those fields.
Keep it private.

For a batch, start with the [example request](docs/examples/workload-request.json).
Map each route to the profile and quota pool its worker actually uses. Include
active jobs and list the permitted routes for each queued job. A high-priority
patch can take the only Codex slot while a documentation job uses Antigravity.
A third job can get a successful `defer` with the reasons its routes were blocked.

Under **Settings → General → Planning preferences…**, the initial defaults
prefer included quota, require more than 10% left in each applicable window
and allow one job per shared pool. Paid suggestions start off. They require
a local ceiling, a separate request budget and an explicit cost bound.
Credits and past spend cannot stand in for an account balance. Your
coordinator controls execution, reservations and actual spending.
See [workload planning](docs/WORKLOAD_PLANNING.md) for both schemas and
a worked example.

To teach your coding agent to check its own budget before big tasks, install
the bundled skill (Codex, Claude Code, and Cursor all read this format):

```bash
mkdir -p ~/.codex/skills/agentmeter && agentmeter skill > ~/.codex/skills/agentmeter/SKILL.md
```

Full schema, skill, and security model in
[docs/AGENT_INTERFACE.md](docs/AGENT_INTERFACE.md).

For an MCP client, [connect the bundled coordinator over stdio](docs/MCP.md).
`agentmeter-coordinator mcp` offers read-only quota recommendations and,
with verified routing preferences, batch previews that account for held slots.
The client starts and stops the helper. AgentMeter never edits client settings.

### Preview T3 assignments and share capacity

These examples require a build that includes the [coordinator helper](docs/COORDINATOR.md)
and its `capabilities` command. Check the installed helper with
[offline discovery](docs/COORDINATOR_DISCOVERY.md) before submitting work.
The installed helper describes each command's inputs, outputs and side
effects. Export the schemas your integration needs by name.

```sh
coordinator=/Applications/AgentMeter.app/Contents/Helpers/agentmeter-coordinator
"$coordinator" capabilities --json
"$coordinator" schema routing-queue
"$coordinator" schema planning-response
"$coordinator" preferences example
```

Open **Settings → General → Set Up T3 Routing…** and choose **Copy Request
for T3**. Ask your T3 agent to save the catalog, then [open it in AgentMeter
and choose your routes](docs/T3_ROUTE_DISCOVERY.md#set-up-routes-in-agentmeter).
You can also [prepare preferences with the CLI](docs/ROUTING_PREFERENCES.md).
Verify which account, model and funding source each worker uses and which
tasks it can handle. Repeat this check after an account change, even if the
T3 IDs stayed the same. Sample IDs are fictional.

To try a queue in the app, open **Usage Details** (⌘D) →
**Preview T3 Routing…** and select your saved preferences. Add up to eight
tasks and change their priorities. [Inspect alternatives and retry
guidance](docs/ROUTING_PREFERENCES.md#preview-routes-in-usage-details)
before assigning work. The preview counts holds and suggests included
quota only. It never reserves a slot or starts a worker.

Supply opaque job IDs, task types and priorities in a
[queue](docs/coordinator/routing-queue.json). Leave prompts, account
names and secrets out of both files.

```sh
"$coordinator" preferences validate --preferences routes.json --json
"$coordinator" plan --preferences routes.json --json --request - < queue.json
```

Inspect the targets and the [retry guidance](docs/RETRY_GUIDANCE.md) for
each deferred job. Two options work with both `plan` and `reserve`.

- `--wait-for-fresh 10` gives the app up to ten seconds to publish a
  relevant update. The helper never requests a refresh.
- `--quota-policy quota-policy.json` applies [your policy](docs/QUOTA_POLICY.md)
  to this call. The [example](docs/coordinator/quota-policy.json) blocks new
  assignments at or below 20% remaining on the primary Codex pool and
  favors usable quota whose limiting window resets within an hour.
  A job already running can consume more than the remaining margin.

To share capacity with other coordinators on this Mac, explicitly
[reserve selected jobs](docs/COORDINATOR_RESERVATIONS.md) with `reserve`
in place of `plan`, keeping the same options. Save each returned job ID
and reservation ID together. **Usage Details** shows occupied slots,
maximum committed cost and expired recommendations. Expired advice does
not free a slot.

Inspect holds with `reservations --json`. After checking job outcomes with
the execution system, [preview a batch](docs/COORDINATOR_RESERVATIONS.md#reconcile-a-batch).

```sh
"$coordinator" reconcile --json --request - < outcomes.json
```

Review each result before adding `--apply` to release confirmed completions
and cancellations. Interrupted jobs stay reserved. The helper never starts
workers or spends money. The stateless `agentmeter recommend` command sees
only the commitments you pass in `inFlight`.

## Project layout

- `Sources/AgentMeter/Providers/` — one file per provider plus the `UsageProvider`
  protocol; each reads local credentials and maps the response to `UsageWindow`s.
  `CodexAppServerClient.swift` talks to the Codex CLI; `CodexAccountConfig.swift`
  holds extra-account config and discovery.
- `Sources/AgentMeter/UsageStore.swift` — dynamic provider list, refresh timer, Codex file watcher, menu bar title and spoken summary.
- `Sources/AgentMeter/SettingsStore.swift` — visibility, refresh cadence, display/alert preferences, Codex accounts, renewal dates.
- `Sources/AgentMeter/MenuContent.swift` + `ProviderUsageSections.swift` — dropdown UI (shared with the Usage Details window); `SettingsWindow.swift` — native tabbed Settings.
- `Sources/AgentMeter/CredentialAssessment.swift` — key-type detection and plain-language explainers.
- `Sources/AgentMeter/SubscriptionRenewal.swift` — renewal-date model and reminder math.
- `Sources/AgentMeter/StatusSnapshotWriter.swift` — opt-in `status.json`.
- `Sources/AgentMeterStatusKit/` — snapshot schema, quota rules, workload planning, CLI parsing, offline schemas and embedded agent skill.
- `Sources/agentmeter-cli/` — the read-only CLI.
- `Sources/AgentMeterCoordinatorKit/` and `Sources/agentmeter-coordinator/` — T3 routing, retry guidance and local reservations.
- `Sources/AgentMeter/Updater.swift` — Sparkle auto-updates.
- `docs/` — [agent interface](docs/AGENT_INTERFACE.md), [Codex accounts guide](docs/CODEX_ACCOUNTS.md), [agent skill](docs/agent-skill/SKILL.md), [releasing](docs/RELEASING.md).
- `scripts/bundle.sh` / `scripts/release.sh` — bundling and signed/notarized release.
- `.github/workflows/` — CI (build + tests); releases are built and notarized locally.

## En español

AgentMeter habla español — la interfaz sigue el idioma de macOS. Translations
for other languages are welcome: all strings live in a single
[String Catalog](Sources/AgentMeter/Resources/Localizable.xcstrings), so adding
a language is a JSON-only pull request.

<p align="center">
  <img src="Resources/screenshot-dropdown-es.png" alt="AgentMeter en español: medidores de uso con tiempos de restablecimiento" width="360" />
</p>

## Support

If AgentMeter saves you from a surprise rate limit, you can
[buy me a coffee](https://www.buymeacoffee.com/fdtorres). Entirely optional.

## Credits

Endpoint formats were validated against the excellent open-source
[CodexBar](https://github.com/steipete/CodexBar) by Peter Steinberger.

Session Context is informed by
[Antigravity Context Monitor](https://github.com/souhhcong/antigravity-context-monitor)
by souhhcong. Its MIT notice is included in the bundled third-party notices.

## License

MIT — see [LICENSE](LICENSE).
