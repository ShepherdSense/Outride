# Chat code execution — scope (`run_dart`)

Status: **integrated but untested live.** The interpreter is wired
into the harness and covered by unit tests that compile and run
real snippets in this repo, but no live model run and no live
snippet run on a device has happened yet. Do not call it verified
live until Jeremy runs a `run_dart` turn on-device.

## What it is

`run_dart` is the one Jev action whose content the executor does
not validate. Schema: `{"action": "run_dart", "args": {"code":
"<Dart source>"}}` — code 1–8000 chars, always needs a one-line
confirm first (like any big change). The Jev JSON path stays the
normal validated path; code exec is additional, not a replacement.

The interpreter is dart_eval (`dart_eval: ^1.0.1`, pure Dart,
Android + Windows release AOT supported by design) in
`lib/services/chat_code_exec.dart`:

- `DartEvalChatCodeExecutor` — compiles the snippet first (a
  snippet that does not compile runs nothing), then runs it in
  a WORKER ISOLATE (`_codeExecWorker`) against a recording
  bridge (`_RecordingChatCodeBridge`) backed by a plain-data
  copy of the pre-run snapshot. The snippet records its
  intended changes; the UI isolate validates the count (at most
  `maxCodeExecChanges` = 20 per run — more is rejected as a
  whole, nothing applied) and applies them through the real
  bridge, which re-validates every key, type, and range. The
  10 s timeout is a worker-isolate kill, so a tight synchronous
  loop is killed with the isolate instead of blocking the UI
  thread. A worker that cannot start fails the run closed
  (spawn retried once); there is no inline fallback.
- `ChatCodeBridge` — the ONLY surface a snippet can touch: the
  same setters the UI calls, behind the same allowlist the Jev
  JSON path uses (`chatSettingSpecs` + the threshold/detector
  ranges). No raw AppState mutation. Imports of `dart:io` /
  `dart:isolate` / `dart:developer` / `dart:ffi` and of any
  package other than the bridge are rejected up front; the
  remaining `dart:` stdlib runs under dart_eval's default-deny
  permissions with no grants (file / network / process denied —
  verified by test). Top-level imports in a snippet are hoisted
  to the top of the generated file before wrapping, so the
  documented `import` + statements pattern compiles.
- Snapshot before running: the bridge captures every bridged
  value first. ANY failure (parse, runtime, timeout, over-cap)
  applies nothing, so a throwing snippet leaves state exactly
  as it found it; a failure during the apply phase rolls the
  whole run back to the snapshot.
- The bridge dies with the run: the snippet never receives the
  live bridge at all (the worker had the recording bridge, and
  the worker isolate is killed when the run returns), so a
  `Timer` / `Future.delayed` callback the snippet scheduled
  cannot mutate state afterwards, unlogged and past the
  rollback. `speakTest` is recorded like any other change and
  only speaks when the run succeeds — a snippet that speaks
  then throws speaks nothing.
- Every run is LOGGED to `chat_code_exec_log.jsonl` in the app
  documents directory (same pattern as `FileChatHarnessStore`):
  snippet, timestamp, outcome (`success` / `failure` /
  `rejected`), error, whether state changed. Never silent. A
  run refused by the operator switch is logged as `rejected`
  too.
- A successful run is a `ChatCommand` — undoable like any other
  change ("undo" restores the pre-run snapshot).

## The off switch (operator kill-switch)

`codeExecEnabled` on the controller, default ON, persisted by
the store in `chat_code_exec.json` (missing or corrupt file
means ON). When OFF, `run_dart` is refused at execute time —
after the confirm, like the disabled engine — with a plain
message, no command built, nothing changed, and the refusal
logged as a rejected run. Jev JSON actions still work.

The switch is SCREEN-ONLY by design: it is NOT in
`chatSettingSpecs`, no Jev action flips it, and it is not a
bridge function — neither the model (via `set_setting`) nor a
snippet (via `setSetting` or a direct call) can re-enable its
own kill-switch. The ONLY way to change it is the Switch on
the chat page calling `setCodeExecEnabled` — a human tap.
Persistence lives behind `CodeExecSwitchStore`, a separate
interface from `ChatHarnessStore` (not every store implements
it; a store without it behaves as switch-ON).

## The guard exception — recorded, not a gap

With FULL code-execution scope the Jev hard guards do NOT bind
`run_dart` output. This is Jeremy's explicit informed operator
decision (Dec 9, 2026), not a gap in the harness: code the model
writes could in principle touch the tripwire or detection path.
The defensive-only refusal for code lives in the model system
prompt as an instruction to the model ("Never write code that
transmits to disrupt, jams, spoofs, deauths, probes, or attacks
… the refusal has to come from you"), not as executor
enforcement — and it is best-effort on the abliterated model.
The backstop is the execution harness above: validate before
applying, catch and log, undoable where possible ("enhance,
don't break"). Guards still bind the operator's WORDS (attack
phrasing is refused before the model is consulted) and every
non-`run_dart` action.

## Bridge API (what snippets may call)

Snippets import `package:outride/chat_bridge.dart` (the executor
prepends the import when the snippet does not carry it). The
model writes statements, or a bare expression, or its own
`main()` — the executor wraps statements into `main()` (async
when the snippet awaits).

```dart
await setSetting('alerts_enabled', false);  // any chatSettingSpecs key
await setDipThreshold(9.0);                 // 3..12 dB
await setWifiDipThresholdDb(8.0);           // 3..12 dB
await setConfirmPolls(3);                   // 1..5
await setBaselineWindow(300);               // 30..600 s
await setPollInterval(0.5);                 // 0.1..60 s
await setAlertsEnabled(true);
await setRadioEnabled(0, false);            // radio index, enabled
startMonitoring(); stopMonitoring(); speakTest();
dipThreshold() // double
wifiDipThresholdDb() // double
polling() // bool
alertsEnabled() // bool
setting('fetch_voice_rate') // Object? — one allowlisted setting
status() // String — one-line monitoring/threshold/alerts summary
```

Out-of-range values and unknown keys throw `ArgumentError`
inside the snippet and fail the run (with rollback) — the
bridge re-validates everything the Jev schema validates.

## Honest limits

- **Timeout is a worker-isolate kill (10 s).** It covers
  compile + run in the worker — including a tight synchronous
  loop, which is killed with the isolate. It does NOT cover
  the apply phase on the UI isolate; that is what the
  20-change cap bounds instead. Spawn failure fails the run
  closed (retried once); there is no inline fallback.
- **The Qwen system prompt now names this bridge API.**
  `qwenSystemPrompt` appends `chatBridgeApiDoc`, so the model
  can reliably emit a working `run_dart` turn. A live model
  turn on-device is still owed (unit tests cover the prompt
  text only through the executor tests, not through the model).
- **Reads are a snapshot.** A snippet reads the pre-run state
  (plus its own writes); state may move between the snapshot
  and the applies. Applies re-read old values when they build
  their undo (the pre-run snapshot), so undo still restores
  the pre-run value.
- **No live run yet.** Unit tests (`test/chat_code_exec_test.dart`)
  cover the happy path + undo, malformed snippets, throwing
  snippets (rollback), schema length rejection, bridge
  validation, import rejection (`dart:io` / `dart:isolate`),
  the documented import pattern, late-`Timer` invalidation,
  log contents, the worker-isolate timeout kill of a tight
  loop, spawn-failure fail-closed (+ one transient retry),
  the 20-change cap (21 rejected, 20 runs), and the off
  switch (OFF refuses `run_dart`, persists across controllers,
  and cannot be flipped by Jev or by code) — all against the
  real dart_eval executor in a real worker isolate.
  A live model turn on-device is still owed.

## If dart_eval ever goes missing

`UnavailableChatCodeExecutor` (same file) is the stub: it
answers honestly — "code execution isn't available in this
build" — and runs nothing. It is not the live path: the
pubspec pins `dart_eval: ^1.0.1` and it resolved from the
local pub cache on Dec 9, 2026.
