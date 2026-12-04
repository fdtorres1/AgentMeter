# Session Context

Session Context is an optional local Antigravity transcript-metadata monitor
in the menu and Usage Details. It is **off by default**, independent of
account quota windows, pace, billing, spending and alerts. Agent snapshot
access does not enable it. Session data stays out of `status.json`, the CLI
and copied diagnostics.

## Setup and selection

1. Open Settings → Session Context and enable the feature.
2. **Add Antigravity folder…** accepts an app-data folder containing `brain`,
   or a Gemini home containing such app-data folders. An empty app-data folder
   can be enrolled before session directories exist.
3. **Discover T3 profiles…** asks for a profiles parent folder. It probes
   the selected folder and bounded immediate profile children, including
   `home`, `.gemini` and `gemini` layouts. This user-initiated directory
   check does not read T3 configuration or transcript contents. For other
   host layouts, add the specific app-data folder instead.
4. New profiles are disabled. Enable each desired source separately, then
   choose an enabled source and session in either usage view.

Labels are generated numbers, never conversation titles, folder names or raw
identifiers. Internal identities digest the canonical profile and session
directory, keeping profiles, parent sessions and child sessions separate.
Paths and digests stay in local preferences/readers. A missing pinned session
becomes unavailable. Disabling an explicitly selected source does not
silently switch profiles.

**Follow most recent** means newest transcript modification among the checked
sessions in the selected profile, not foreground editor activity. Catalogs
check up to 256 session directories and 2,048 directory entries per directory
pass. A limit notice qualifies follow and selection as using the shown
subset. Up to 64 profiles can be enrolled. Descendant symlinks are rejected.

## Schema and measurements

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

No model receives an assumed capacity. A meter appears only for a positive
**User-configured capacity**. Enter zero to return to unknown capacity.

## Estimated warmth

**Last completed request** shows measurements and observation time.
**Estimated cache warmth** predicts next-request reuse using that time and
a TTL assumption. The default prior is five minutes, adjustable from one to
sixty. The estimate is likely warm before the last 20% of the interval,
expiring during that final 20%, and likely cold afterward. The approximate
countdown uses a local display clock. Zero measured reuse can still seed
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
fresh complete request after catch-up; the history notice remains visible.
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
T3-shaped folders, parent/child isolation, real watcher delivery, symlink
rejection, rotation, late reads, opt-out, clocks and quota/export isolation.
Existing local-transcript and network tests are explicitly opt-in through
`CODEX_LOCAL_SESSION_TEST=1` and `CURSOR_LIVE_TEST=1`.

Public synthetic schema tests do not establish compatibility with every
Antigravity/T3 build. A host-produced, explicitly designated non-sensitive
session still needs to confirm a particular installed host's filenames and
field semantics. Synthetic bundle/UI checks must be reported separately from
this live host gate. Private or clinical transcripts are not needed.

Other providers, session export, learned TTLs, cost savings and automatic
compaction remain deferred.
