# Session Context

Session Context is an optional local Antigravity and Codex metadata monitor
in the menu and Usage Details. It is **off by default**, independent of
account quota windows, pace, billing, spending and alerts. Agent snapshot
access does not enable it. Session data stays out of `status.json`, the CLI
and copied diagnostics.

## Setup and selection

1. Open **Settings → Session Context** to see available profiles. Newly
   detected profiles are unchecked. Codex offers the default home and the
   extra homes configured in AgentMeter, even when they have no sessions.
   The list uses preferences alone. Quota visibility, account detection and
   agent access never select a session profile or start monitoring.
2. Check the profiles you intend to use and click **Monitor selected
   profiles**. Consent applies per profile. AgentMeter catalogs one selected
   profile and opens its selected transcript. **Pause monitoring** stops
   reads while keeping approved profiles and the current selection.
3. Use the session switcher in the menu or Usage Details to choose an enabled
   profile, pin a session, or **Follow latest update**. A missing pin stays
   selected and shows as unavailable. Disabling the current profile requires
   choosing another one before AgentMeter switches.
4. Use **Advanced** for manual folders or estimate settings.
   **Add Antigravity folder…** accepts the app-data folder containing
   `brain`. **Choose T3 profiles folder…** searches only within the folder you
   select, using the bounded legacy directory probes for custom layouts.

Antigravity discovery checks for a `brain` directory at these app-data roots:

| Source | Default app-data root |
| --- | --- |
| Antigravity App | `~/.gemini/antigravity` |
| Antigravity CLI | `~/.gemini/antigravity-cli` |
| T3-managed Antigravity | `~/.t3/userdata/providers/antigravity/<provider digest>/antigravity-acp` |

Google documents the [App and CLI transcript location](https://antigravity.google/docs/hooks).
The T3 path follows the [v0.1.11 default state directory](https://github.com/pingdotgg/t3code/blob/v0.1.11/apps/desktop/src/app/DesktopStatePaths.ts),
[ACP launch arguments](https://github.com/pingdotgg/t3code/blob/v0.1.11/apps/server/src/provider/antigravityAuthSupport.ts)
and [maintainer description of the profile directory](https://github.com/pingdotgg/t3code/issues/42403#issuecomment-7143545644).
Detection probes directory metadata and skips symlinks. It does not open T3
configuration, logs, or transcripts. Other versions and nondefault roots may
need the manual app-data folder. A detected folder alone does not establish
that its transcript telemetry works with the parser.

Use **Rename…** to supply an optional local profile nickname. The session list
uses generated labels and relative file activity. Technical model names appear
in Usage Details after a session has been selected and observed.
Internal identities digest profile and session paths,
keeping pins stable and separating profiles, parent sessions and child
sessions. Approved paths and digests stay in local preferences and readers.

**Follow latest update** uses the newest transcript modification among the
checked sessions in the selected profile. It does not track foreground
activity. Antigravity checks up to 256 session directories and 2,048 directory
entries per pass. Usage Details shows a notice when the session chooser uses a
bounded subset. Up to 64 profiles can be enrolled.

## Codex schema and measurements

Only the selected and approved home is scanned. The default is `~/.codex`.
Configured extra homes use absolute paths or `~/` paths. Removing or moving
an extra home revokes its enrollment. The monitor never searches for other
homes, signs in, launches a CLI or contacts a provider.

Supported files are `sessions/YYYY/MM/DD/rollout-*.jsonl` under the selected
home. The catalog visits newer date directories first with a shared budget
of 2,048 entries across the tree. It offers up to 256 files by modification
time within that scan. An older folder with new activity can be missed, and
a pin outside the bounded catalog stays unavailable. The profile and full
relative filename distinguish sessions, even across matching filenames.
Symlinks are rejected at directory traversal and file open.

The adapter follows OpenAI's [Codex protocol](https://github.com/openai/codex/blob/main/codex-rs/protocol/src/protocol.rs)
(`TokenCountEvent`, `TokenUsageInfo`, `TokenUsage::tokens_in_context_window`
and `non_cached_input`). A synthetic pair of records follows.

```jsonl
{"type":"turn_context","payload":{"model":"example-model"}}
{"timestamp":"2026-12-04T12:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":9000},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50,"total_tokens":1050},"model_context_window":200000}}}
```

The meter uses the **raw last request total** of 1,050. Input of 1,000
already includes the 800 cached tokens, giving 200 new tokens and 80%
measured reuse. Output of 50 includes any reasoning output. The meter
requires positive input and a reported total consistent with input plus
nonnegative output. Missing or invalid components remain unavailable.
An absent or incompatible cache count hides reuse and new input only.
The reported window applies to that observation. A manual capacity takes
precedence. This raw ratio can differ from the Codex CLI percentage,
which adjusts for a baseline. It does not predict the next prompt size.

The cumulative total is used only to distinguish otherwise identical usage
snapshots. It never contributes tokens to the reading. Repeated snapshots and quota-only
events cannot advance the displayed report time. Identical consecutive
requests can be indistinguishable without a changing cumulative marker.
Timestamps refer to the observed usage event. Old reports keep their age
even after a successful file check. A source check older than five minutes
is flagged separately. Missing, reversed and future times are unavailable.
There is no Codex cache warmth prediction.

The parser accepts a bounded technical model name from `turn_context`.
A model transition, `compacted`, `context_compacted`, `thread_rolled_back`,
invalid telemetry or a dropped record clears the preceding measurement.
Zero-input synthetic fill events cannot establish a request. A new
`session_meta` record or file generation resets all parser state.
Missing history can hide the model or the original event behind a repeated
snapshot. The rollout format is version-dependent and has only been tested
here with synthetic fixtures.

## Antigravity schema and measurements

The adapter follows the public
[Antigravity Context Monitor format](https://github.com/souhhcong/antigravity-context-monitor/tree/a97d441dcb56578015d0c59321f00a76d2833f8a)
at commit `a97d441dcb56578015d0c59321f00a76d2833f8a`. The native parser
adapts its metadata/state concepts; its
[MIT notice](../Sources/AgentMeter/Resources/ThirdPartyNotices.txt) ships in
the application resource bundle. No Node runtime or sidecar is included.

The selected app-data folder is expected to contain:

```text
brain/<internal-session-directory>/.system_generated/logs/transcript_full.jsonl
```

`transcript.jsonl` is the fallback if the preferred file is absent or
unreadable. A synthetic supported record is:

```json
{"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-04T12:00:00Z","model":"example-model-high","input_tokens":200,"cache_read_tokens":800,"output_tokens":30}
```

For **this format**, input tokens are new input. Context is new input plus
cache reads (1,000 here); measured reuse is cache reads divided by context
(80%). Output is separate. Missing, negative, fractional, Boolean,
overflowing or incompatible counts are unavailable, never zero-filled.
Statusless responses require token evidence. Non-`DONE` and zero-context
responses are incomplete.

Only record type/status/source, request time, a bounded technical model ID,
token counts and plan-transition tool **names** are decoded. Arguments,
results, prompts, thinking, file content and titles are not model fields.
`CHECKPOINT` with `DONE` or positive output-token evidence invalidates the
cache prediction. Content-only checkpoint completion cannot be established
by this allowlist. Model effort and planning/execution changes are tracked.

## Menu and Usage Details

The menu shows a session switcher and the measured context and age of the
last reported request. In **Settings → Session Context → Advanced**, use
**Set capacity…** next to an enrolled profile to configure its capacity in
tokens. A capacity enables a meter that follows the Display setting for used or remaining.
Used shows the measured token count and remaining shows capacity minus that
count, floored at zero. The bar stops at full and a text notice gives the
number of tokens over capacity. **Clear capacity** restores the reported
Codex window if available. Otherwise the meter shows the measured count
by itself. An existing shared capacity transfers to each
already enrolled profile on upgrade. If no profiles were enrolled when you
set the shared capacity, it transfers to the first profile you approve for
monitoring. Switching profiles switches the capacity as well. Missing counts or
request times are identified when unavailable.
An old source check is flagged separately from the age of the last request.

**Pin session context in the menu bar** is off by default. Select it in
**Settings → Session Context** to add the selected session to the closed menu
bar in Full or Compact mode, on its own or alongside provider quotas. The
pin shows a compact measured count (for example, `Ctx 84K`), or an explicitly
labeled used or remaining percentage with a configured or reported capacity. It flags
overage, pauses, stale checks and unavailable readings. The freshness check
uses five minutes for Codex and the configured cache lifetime for
Antigravity. It updates while the menu is closed.
Icon only mode includes context in the VoiceOver description and keeps the
quota icon. Pinning does not start monitoring or give AgentMeter access to
transcripts.

**Details** opens Usage Details for the selected session, with exact token
counts, measured reuse, technical model, timestamps and capacity provenance.
Antigravity also shows the phase and cache estimate with any active blocker.

## Antigravity estimated warmth

**Estimated cache warmth** predicts next-request reuse using the request time and
a TTL assumption. The default prior is five minutes, adjustable from one to
sixty. The estimate is likely warm before the last 20% of the interval,
expiring during that final 20%, and likely cold afterward. Zero measured reuse can still seed
the next request's cache. Cold does not mean lost conversation context.

Missing telemetry, incomplete records, invalid/backward clocks and stale or
unavailable sources yield unknown. Checkpoint/model/effort/known phase changes
yield reset until a subsequent consistent complete request. Request timestamp
high-water tracking survives these transitions and resets with file generation.
The source must have been checked within the chosen TTL. Routing, eviction
and prefix changes can invalidate the estimate early. No server-confirmed
expiration, learned TTL, keepalive request or dollar-savings claim is made.

## Reader lifecycle and privacy

Only the selected enabled profile is cataloged; only its selected transcript
is opened. Initial history is limited to the last 1 MiB. Each pass reads at
most 256 KiB of new bytes plus small fingerprints. Records over 256 KiB are
dropped. One bounded unfinished record remains buffered until completion or
teardown. **Raw transcript records can contain conversation text**: those
bytes necessarily enter transient read/partial buffers even though metadata
decoding discards the text fields. This is not equivalent to never accessing
transcript content bytes. No transcript archive, prompts, tool output, paths
or raw identifiers are logged, exported or sent to a provider.

Missing initial history or a dropped record suppresses predictions until a
fresh complete request after catch-up. Usage Details identifies limited history
as the active blocker and clears the waiting message when a fresh estimate is
established. The history caveat remains in Usage Details.
Partial records preserve the prior measurement while making warmth unknown.
Watchers coalesce events over 200 ms; a local 15-second check covers missed
events and directory creation. Catch-up passes are spaced by 250 ms.
Opt-out and selection changes release watchers and partial buffers. Generation
guards reject late catalog/read results. Canonical scopes and `openat`
traversal reject symlink escapes. Appends, partial lines, truncation,
replacement and rotation are covered by synthetic tests. A same-inode rewrite
that grows while preserving the sampled prefix, consumed boundary and old
tail can be indistinguishable from append under bounded I/O; append-oriented
transcripts are the supported contract.

## Verification boundary

Swift tests use synthetic transcripts and temporary profile trees, including
T3-shaped folders, consent and selection read counts, legacy preference
migration, parent/child isolation, watcher delivery, symlink rejection,
rotation, late reads, opt-out, clocks and quota/export isolation. Offscreen
AppKit fixtures exercise the 320-point menu with a small-display constraint
and representative quota data, including used, remaining, over-capacity,
unknown-capacity, stale-source and missing-pin states. The same fixtures can
be rendered with English or Spanish strings. Menu interaction and VoiceOver
behavior require interactive checks.
Existing local-transcript and network tests are explicitly opt-in through
`CODEX_LOCAL_SESSION_TEST=1` and `CURSOR_LIVE_TEST=1`.

Public synthetic schema tests do not establish compatibility with every
Antigravity, T3 or Codex build. A host-produced, explicitly designated non-sensitive
session still needs to confirm a particular installed host's filenames and
field semantics. Synthetic bundle/UI checks must be reported separately from
this live host gate. Private or clinical transcripts are not needed.

Other providers, session export, learned TTLs, cost savings and automatic
compaction remain deferred.
