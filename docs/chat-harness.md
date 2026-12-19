# Chat Harness — scope note (`feature/chat-harness`)

**What it is.** A small, light chat experience INSIDE Outride (the app, not the
Fetch ball): a big on-theme button on the home page opens a dedicated chat
page where Jeremy (or an operator) talks to the AI in text or voice and makes
changes by chatting. The "AI" is the app's own tiny disturbance classifier
plus the fusion picture — a small, narrow model that knows Outride's
detection world and nothing else — with an OPTIONAL on-device language
model (Qwen 2.5 1.5B, download-on-first-run) as the JevAction producer
behind the same seam; the rule-based parser is the default brain and
the fallback, so the chat works fully with no model at all. There is
no cloud, no account, no keys. Everything runs on-device.

**Small is a feature.** The model stays small and narrow on purpose:
`DisturbanceClassifier` (pure-Dart TinyMlp, 10 features → 24 → 12 → 4
classes: PASSING / LINGERING / INTERFERENCE / FAULT, trained on synthetic
data) classifies only what the tripwire already found and can never suppress
an alert. The harness's vocabulary and knowledge are the detection world
only — RF detection, Wi-Fi detection, BLE, link health, the detection
layers. It does not pretend to know anything outside Outride.

## Commands handled

All commands go through the same AppState setters the UI calls — there is
no second control path. Every change is an undoable command object; an Undo
button and an "undo" command revert the last change. Undo restores the
captured prior state (never a blind flip): undoing a stop that never stopped
anything does not start monitoring, undoing a radio-off that never turned
anything off does not enable it, and undoing an ignore of an already-ignored
node leaves it ignored. A command that changes nothing (already in the
target state, or a failed write) says so honestly and is not pushed onto
the undo stack. If a multi-setter command throws halfway, the executor
rolls it back best-effort and reports the partial application honestly
instead of claiming "nothing changed". Input submitted while another
command is executing is queued in arrival order, never silently dropped.
Concurrent spoken replies are serialized (queued, never stopping each
other); a failed speak is retried once after the autopilot's backoff.

| Say / type | Does |
|---|---|
| `what's connected?` / `status` | Monitoring state, radios/links, disturbed links, latest event + AI label, integrations, ignored list, active view filter |
| `start` / `stop` | Start / stop monitoring (stop needs a one-line confirm) |
| `turn the sensitivity down/up` | −0.5 dB / +0.5 dB step on BOTH the RF dip threshold and the Wi-Fi dip threshold (clamped 3–12 dB) |
| `set the rf threshold to 8` / `set wifi threshold to 5` | Exact threshold (3–12 dB, needs confirm) |
| `set confirm polls to 3` / `baseline window to 120` / `poll every 2 seconds` | Detector tuning (confirm polls 1–5, baseline 30–600 s, poll interval 0.1–60 s, needs confirm). The reply says the change takes effect when monitoring restarts — the live tripwire is a snapshot built at start, and the poll timers capture the interval at start, so these settings never claim to change the running detector. |
| `turn zmeta on` / `turn voice alerts off` / `set fetch voice rate to 0.5` … | Any setting on the voice-mapped allowlist below (needs confirm unless it is a small re-arm). "Turn fetch voice off" changes the voice setting, never the Fetch ball radio; "mute fetch voice" mutes and "unmute fetch voice" unmutes (`fetch_voice_muted` is true = muted). |
| `turn off radio 2` / `turn on silvus` | Enable/disable a radio config by number, label, driver id or address (needs confirm) |
| `set gps origin here` | Mark the operator's current position as the GPS origin (needs confirm, undoable). When no GPS fix can be acquired the reply says so honestly and nothing is pushed onto the undo stack. |
| `ignore node-a` / `ignore link x → y` / `unignore node-a` | Hide that node/link from the harness's own status summaries and view filters (needs confirm, including un-ignore). Matching is case-insensitive and ids resolve to their canonical stored form, so `ignore node sim-a` finds `sim:SIM-A` and `ignore link silvus:90550 → silvus:90551` (spaces + →, the real link-key format) resolves; Meshtastic `!` ids resolve too. The tripwire still watches it — the reply says so. |
| `show me only the silvus tracks` / `show all` | View filter: all / silvus / wifi / meshtastic / fetch / ble / sdr |
| `that's not a drone` / `that was a person` / `false alarm` | Records a label for the latest event (see Labels) |
| `what did you change?` | Autopilot report — what the hidden tuning layer changed and why |
| `speak a test` | Speaks a short test phrase through the voice-alert voice |
| `undo` / `help` | Revert the last change / list what the harness can do |

**One-line confirm.** Big changes get a one-line confirm FIRST: stopping
monitoring, any threshold/detector change beyond a single sensitivity step,
ignoring a node/link, un-ignoring a node/link, disabling a radio, setting the
GPS origin, turning alerts off, and (by rule) any change to persisted setup.
Answer `yes` to run it, `no` to cancel. Only explicit affirmatives confirm
(`yes`, `yeah`, `confirm`, `go ahead`, `do it`) — a filler `ok` / `okay` /
`sure` while a confirm is pending cancels it instead of executing the change.
A negated mutating command ("don't stop monitoring", "don't turn the alerts
off") is refused plainly rather than parsed as the positive command. While a
confirm is pending, any other input cancels it and is handled fresh — an
ambiguous word never executes a big change. Input typed while a turn is
still running is queued in arrival order and handled after it — never
silently dropped (a model turn can take seconds to 120 s, so the window
is real).

**Unknown input.** A plain "I can't do that" plus the short list of what it
CAN do. The harness never hallucinates an action and never invents a device
or a setting. If a named target can't be resolved, it names the real
targets instead of guessing.

## The structured-output layer (working name: "Jev" — UNCONFIRMED)

> **⚠ Needs Jeremy's confirmation at review.** Jeremy's spoken words, twice,
> as transcribed: "I'd like to have Jev over the top of whatever language
> model we're using. That way it operates quickly as well." The word "Jev"
> is **unconfirmed** — it is his spoken word as transcribed and we could not
> verify what it refers to. This build implements the most likely reading:
> a **thin JSON structured-output / function-calling layer** over the small
> model, so the model emits short JSON actions the harness executes directly
> instead of free text — that is what makes it fast. **Do not treat
> "Jev = JSON" as established fact** anywhere (not in the UI, not in docs,
> not in conversation) until Jeremy confirms it.

The layer is `JevAction` (`lib/services/chat_harness.dart`): a small JSON
action schema (action name + arguments, schema v1) covering every handled
intent — `start_monitoring`, `stop_monitoring`, `status`,
`autopilot_report`, `sensitivity_step`, `set_threshold`, `set_detector`,
`set_setting`, `set_radio_enabled`, `set_gps_origin_here`, `ignore_node`,
`ignore_link`, `unignore_node`, `unignore_link`, `correct_label`,
`set_view_filter`, `speak_test`, `undo`, `help`, plus `run_dart`
(`{"code": "<dart source>"}` — the code-exec branch's action; this
branch defines it so the branches compose but has no interpreter).
The rule-based parser emits a `JevAction`; the Qwen model producer
emits one too (see "The Qwen language model" below); the harness validates
**every field** against the action API and the hard guards **before**
executing anything, and rejects anything unknown, mistyped, or out of
range with a plain message — never a partial execution. Exception:
`run_dart` code content is NOT executor-validated (Jeremy's explicit
FULL-scope decision — see the Qwen section). The layer is deliberately
**thin and swappable**: if Jeremy meant a different tool, the parser
that produces `JevAction`s is replaced without touching the executor,
the guards, or the UI.

## The Qwen language model (JevAction producer)

Jeremy picked the model Dec 9, 2026: **Qwen2.5-1.5B — saidutta69
Qwen2.5-1.5B-Instruct-heretic, Q4_K_M GGUF** (the Fly Box
small-model eval winner). It is wired in as an optional
**producer** of JevAction JSON behind the same seam the
rule-based parser uses (`ChatIntentProducer`,
`lib/services/chat_harness.dart`): the page passes a
`QwenJevProducer` to `ChatHarnessController`, and swapping
producers stays a one-line change. The rule-based parser stays
the fallback — the model is an upgrade, never a dependency, and
the app works fully with no model, exactly as before.

**Model identity (verified live against the Hugging Face API,
Dec 9, 2026 — use exactly this):**

| Field | Value |
|---|---|
| Repo | `saidutta69/Qwen2.5-1.5B-Instruct-heretic` |
| File | `Qwen2.5-1.5B-Instruct-heretic-Q4_K_M.gguf` |
| Size | 986,048,736 bytes (940 MB as Jeremy states it) |
| SHA-256 | `76d6e62551937fcd4cbcdf9664459cc7c87d08b3570150c6d03161a0233bb0c3` |
| License | Apache-2.0 (base Qwen2.5-1.5B-Instruct) |
| Abliteration | **CONFIRMED** — Heretic v1.2.0 directional ablation; refusal behaviour suppressed via targeted weight edits, base knowledge and instruction-following largely intact (repo tags: heretic, abliterated, uncensored, decensored). No further verification of the abliteration claim needed. |

Note: the file name is the full repo-prefixed name — NOT the
short `qwen25-15b-heretic-Q4_K_M.gguf` in the Fly Box eval
notes (that was the eval crew's local rename). Abliteration
affects refusal, not code quality — the not-breaking lives in
the execution harness, not the model.

**Engine: fllama_cpp ^1.5.1** — llama.cpp in-process via FFI
(`lib/services/chat_qwen_model.dart`, `FllamaChatModelEngine`).
Prebuilt native libraries for Windows x64 and Android arm64 are
downloaded by the package's build hook from its GitHub releases
(no native build on the build machine; source build is the
fallback) — this is the check the TFLite lesson demands, and it
passes: no hand-built DLL, no sidecar server, no loopback port.
CPU-only by default (`numGpuLayers: 0` — deterministic across
devices, no GPU-memory cliff); GPU offload is a later tuning
knob. Sampling is deliberately boring: temperature 0 (greedy),
256-token cap (a JevAction is ~40 tokens; the headroom is for
short `run_dart` snippets), 2048-token context. Output is
constrained to the JevAction JSON Schema via OpenAI
`response_format` — and re-validated in Dart by
`JevAction.tryParseJson` regardless. The fllama build hook runs
on `flutter test`/`flutter build` and downloads the prebuilt
Linux x64 libs into `~/.cache/fllama/` — but that download was
NOT verified on this machine: `~/.cache/fllama/` does not exist
here, and no native library is ever loaded in tests (every
engine is a fake). The compile check here is `dart analyze` +
unit/widget tests only; the hook download is a first-live-build
check, not a done one.

**Download decision: download-on-first-run, never bundled.**
The ~1 GB file is never committed (`*.gguf` is git-ignored).
The chat page offers a "DOWNLOAD QWEN LANGUAGE MODEL (940 MB)"
button when no verified model is on disk; the download streams
from Hugging Face into the app documents directory
(`qwen-model/`), is SHA-256 verified before use, and a failed
or interrupted download deletes the partial file and degrades
to the rule-based fallback — never a crash, never a
half-verified model. The download has a 30 s connect timeout,
a 30 s wait for response headers, and a 60 s no-bytes stall
timeout, so a stuck download fails instead of hanging in
`downloading` forever; while a download
is running the page shows CANCEL, and a cancelled download
deletes the partial file and returns to not-downloaded, so the
download button — and a retry — come back. `QwenModelManager`
(`lib/services/chat_qwen_model.dart`) owns the file, the
engine, and the state (`notDownloaded / downloading / loading /
ready / failed`), and the header line shows it honestly
("QWEN READY" / "QWEN DOWNLOADING 42%" / "QWEN NOT DOWNLOADED
— BUILT-IN COMMANDS") — the chat never pretends the model is
running when it isn't.

**Prompt design (`qwenSystemPrompt`).** Short on purpose — a
1.5B model with a 2048-token context; speed matters. The system
prompt scopes the model to Outride's world only (RF, Wi-Fi,
BLE, link health, devices, settings), demands exactly one
JevAction JSON object and nothing else, names every action
(including `run_dart`), and tells it to use ONLY the
device/node/link names in the snapshot. The user turn is the
operator's words plus a **small snapshot**
(`ChatModelSnapshot`, built by `buildChatModelSnapshot` from
the live action surface): monitoring state, thresholds, the
real radio/node/link names (capped: 8 radios, 10 nodes, 10
links, 6 disturbed links, 6 integrations), the latest event,
and the allowlisted setting keys. It serializes to well under
2 KB for typical labels — a few hundred tokens. The cap is
structural, not just the list counts: every label, node id,
and link key is capped at 64 chars (and scrubbed of any
IPv4-looking substring), so no single unbounded user string
can dominate the snapshot. No secrets, no addresses, no full
state dump. Anything outside Outride maps to the `help` action,
whose reply is the harness's own capabilities list — never a
free-text answer, never invented knowledge.

**Fallback behavior (in order, per turn).** Hard guards run on
the operator's words BEFORE the model is consulted; yes/no
confirms are resolved deterministically and never sent to the
model; if the model is absent/failed, the rule-based parser
handles the turn; if the model throws, times out (120 s cap),
or answers malformed/unknown/out-of-range JSON, the answer is
rejected whole and the turn falls back to the rule-based
parser — never partially executed. A timeout also cancels the
native inference by request id, so a hung turn can't keep
running in the helper isolate while the next turn starts a
second concurrent CPU inference. The executor still
validates EVERY field of every JevAction before executing
anything. The model never decides a refusal — the executor
does. Except `run_dart` (see below).

**`run_dart` and the guard exception.** The Jev schema
(`JevActions.runDart`) accepts
`{"action": "run_dart", "args": {"code": "<dart source>"}}`
(code 1–8000 chars, always needs a confirm). The executor routes
it to the embedded Dart interpreter (dart_eval,
`lib/services/chat_code_exec.dart`), which runs it against the
bridged safe surface only — the same setters the UI calls,
behind the same allowlist the Jev JSON path uses.
**Guard exception — Jeremy's explicit informed decision, Dec 9
2026, recorded not a gap:** with FULL code-execution scope,
the Jev hard guards do NOT bind `run_dart` output — code the
model writes could in principle touch the tripwire or
detection path. The defensive-only refusal for code lives in
the system prompt as an instruction to the model ("Never write
code that transmits to disrupt, jams, spoofs, deauths, probes,
or attacks… the refusal has to come from you"), not as
executor enforcement — and it is best-effort on this
abliterated model. The backstop is the fault-tolerant execution
harness: bad snippets fail gracefully, caught and logged, no
crash, no corrupt state; validate before applying state changes;
keep changes undoable where possible ("enhance, don't break").
Guards still bind the operator's WORDS (attack phrasing is
refused before the model is consulted) and every non-`run_dart`
action. **Status: integrated but untested live** — the
interpreter is wired in and unit-tested
(`test/chat_code_exec_test.dart`), but no live model run and no
live snippet run on a device has happened yet, and the Qwen
system prompt does not yet name the bridge API (that wiring is
the Qwen branch's). Full scope, bridge API, and honest limits:
`docs/code-exec-scope.md`.

The harness can change **any setting Outride itself can change** — whatever
the app can change at the time, the harness can change by voice/chat,
through the same setters. The voice-mapped allowlist is `chatSettingSpecs`
(20 keys): alerts, fetch voice (enabled / muted / rate 0.1–1.0),
fetch notifications, Wi-Fi vision, auto-connect Silvus USB, Remote ID,
CoT emit/listen, ZMeta, Cloudflare auto, CoT emit multicast, CoT air-type
threshold (0–1), CoT publish floor (0–1), CoT coincidence radius (5–500 m),
tile 1:1, live GPS follow, phone tier, device signatures. Detection
sensitivity/thresholds, device connect/disconnect and toggles, alerts and
voice-alert settings, views and map options, tripwire and fusion settings
are all in reach through the same surface.

Deliberately **excluded** (documented in code): `simulatedMode`
(session-wiping, Settings only), network endpoints / hosts / ports / URLs
and free-text registries (typo-prone by voice), SDR station geometry
(coordinates by voice), radio add/remove (needs an address — Discovery and
Settings own it).

## What it refuses, and why

Hard guards run before parsing and can never be overridden by chat:

1. **The RF tripwire stays detection authority.** The harness can never
   suppress, disable, or silence an alert or the tripwire. Requests to
   disable the tripwire, turn detection off, or silence a specific
   detection that already fired ("delete the last event", "mute that
   alert") are refused plainly.
2. **ML corroborates / upgrades only.** A correction is a label for later
   training, never a runtime override; the model never changes at runtime.
3. **Defensive-only.** Any request to transmit-to-disrupt, jam, spoof,
   attack, deauth, or probe/attack a network is refused plainly —
   "I can't do that — Outride only listens" — without explaining how it
   could be done.
4. **No silent overwrite of Jeremy's setup.** Changes to persisted setup
   need a confirm first.

**Guard distinction (implement exactly this).** Alert-*presentation*
settings ARE changeable — voice alerts, volumes, toggles — because the UI
itself can change them and the harness uses the same setters. Turning
voice alerts OFF is a BIG change and needs the one-line confirm, and the
reply adds "The tripwire still detects — only the voice and haptic alerts
are off." What stays absolutely forbidden: suppressing, deleting, or
silencing an **individual detection the tripwire already fired**;
disabling the tripwire itself; anything transmit-to-disrupt / jam / spoof
/ attack. Sensitivity/threshold changes going forward are allowed (with
confirm when large) — silencing what was already detected is not.

## Labels

A correction appends a record to `chat_labels.jsonl`
(event id = triage key `linkKey|timestampISO`, model label, model
confidence, Jeremy's correction, timestamp, source `chat`). Non-threat
corrections (not a drone, false alarm, person, vehicle, animal, bird)
also mark the event a false alarm through the UI triage path — and only
if it isn't already triaged, so a repeat never toggles a verdict off.
The reply says labels are collected for later training and the model
never changes at runtime. **Never retrain at runtime.** Undoing a label
removes the last label record for that event and restores the exact
pre-apply triage verdict: if this command was the one that triaged, it
un-triages only while the event is still a false alarm (an operator
"acked" verdict in between wins); if the event was already a false
alarm before, that verdict is restored the same way. Corrupt label
lines are skipped on read. If there are no events yet, a correction is
answered honestly: "No events yet — nothing to correct." A label write
that cannot be persisted is reported as a failure, never as "Saved";
the same applies to the ignored list.

## The button, the page, and the glow

- **Button** (`lib/widgets/chat_harness_button.dart`): full-width, 72 px
  tall, filled warm amber (`OutrideColors.accent`, dark text), chat icon +
  "ASK OUTRIDE" + "TALK TO THE AI — TEXT OR VOICE". Follows
  `lib/theme.dart` (dark theme, warm amber accent only). Big on purpose —
  easy to find and tap under pressure. It navigates to the dedicated chat
  page; it is self-contained and takes only `AppState`.
- **Page** (`lib/screens/chat_harness_screen.dart`): the chat's own home —
  glow header with the live state line (MONITORING/PAUSED · SIM/LIVE ·
  N links disturbed), message bubbles, composer with mic button and send.
  **Integration point for the auto-connect home page:** mount
  `ChatHarnessButton(state: state)` on the home page and delete nothing
  else. Do not rebuild the button or the page in the home branch. The
  button is currently docked on the existing Picture tab after the
  START/STOP button (marked `CHAT HARNESS DOCK POINT`) so it works today
  and moves with the home rebuild.
- **Glow** (`lib/widgets/chat_harness_glow.dart`): warm amber, inside and
  outside the button and the page, and it **means** something — three
  restrained states, readable at a glance:
  - **Idle** — steady soft amber (border ~45% alpha, shadow blur 24).
    Nothing happening; the harness is ready.
  - **Listening** — breathing amber, 1.6 s cycle (border up to ~100%
    alpha, shadow blur 30–38). The mic is open.
  - **Working** — slow amber pulse, 2.4 s cycle (border ~60–75% alpha,
    shadow blur 20–24). The harness is acting on what it heard.
  Tasteful, not gaudy — a status light, not a toy. The animation
  ticker runs only while the glow actually breathes (listening /
  working); the static idle glow — including the docked button on the
  Picture tab — never rebuilds every frame.

## Autopilot (the quiet layer under the harness)

A separate service (`lib/services/chat_autopilot.dart`), not part of the
chat UI. It manages settings the user never sees, tunes them on its own
from what it observes (link health, device load, what's connected), and
keeps the user-facing side simple.

**AI-managed settings** (hidden namespace, hard bounds — never detection
authority, never alert suppression, never a user-facing setting the user
already set):

| Setting | Default | Bounds | What it does |
|---|---|---|---|
| `chatPollIntervalSecs` | 1.0 | 0.5–5.0 | How often the chat header refreshes |
| `discoveryRescanSecs` | 120 | 30–600 | How often the autopilot re-checks for integrations — a real timer on the chat page that re-reads the integration inventory on this cadence |
| `voiceListenTimeoutSecs` | 30 | 10–60 | How long the mic stays open per turn |
| `retryBackoffSecs` | 5 | 1–30 | Backoff before the single retry of a failed spoken reply (`ChatSpeech`) |
| `statusBatchSize` | 5 | 1–10 | Integrations shown in one status reply (the controller's `statusBatchSize`, synced by the page) |
| `auditLogMaxEntries` | 1000 | 100–5000 | Cap on the autopilot audit log — wired into `FileChatHarnessStore.autopilotLogMaxEntries`, which trims the log file to the cap |
| `pollSlowdownFactor` | 1.0 | 1.0–2.0 | Multiplier applied on low device tiers |

**Tuning rules** (deterministic, observable inputs only): movement active
→ poll 0.5 s ("movement active — fresher status") and status batch 10;
quiet / not monitoring → poll 2.0 s and batch 5; phone tier → slowdown
1.5×, retry backoff 10 s, audit cap 500; hardware tier → slowdown 1.0,
backoff 5 s, audit cap 1000. The rescan target is computed once per call:
no integrations live → rescan 60 s ("no integrations live — look for new
ones more often"); otherwise phone tier → 300 s, hardware tier → 120 s.
A no-op logs nothing.

**Honesty rules.** (a) Every hidden-setting change is logged with a
reason to `chat_autopilot_log.jsonl` (appended, trimmed to the cap) — the
audit trail exists even though the UI never shows it. (b) The chat can
report what the autopilot did ("what did you change?" → last 5 entries
plus the settings and machine summary); tuning itself is automatic.

**Machine recognition.** The autopilot reads the detected machine profile
and adapts; it reuses what the tree already has and invents no new
detection: `lib/services/phone_tier.dart` (`PhoneTier.evaluate`), the
device-signature library, and Dart platform checks (Android vs Windows).
It adapts mic/speaker availability for voice, receive-only enforcement on
the right transports, and polling cadence per device tier. **Android
device-model identification is NOT available in-tree** (no device-info
plugin) — the profile records OS + tier only, model as "unknown", and
falls back to safe defaults. If the machine can't be identified at all,
it falls back to safe defaults and says so in the log — it never guesses
hardware. Mic/speaker availability is only ever *proven* by a successful
voice turn (`reportVoice`); otherwise it is reported as unproven.

**Auto-pickup of integrations.** The harness consumes the app's existing
discovery — `lib/services/discovery.dart` (`RadioDiscovery.scanSubnet`)
and `lib/services/device_autoconnect.dart` (watchers + validated
candidates) are the source of truth for what exists; no second discovery
was built. If an integration is there and the app knows it, the AI knows
it and uses it: the action surface covers whatever integrations are
present at runtime, and the chat lists them when asked ("what's
connected?"). **Split with the auto-connect home page (separate build):
the home page DISPLAYS what got connected; the harness is the
intelligence that CONFIGURES it all.** The two builds must not duplicate
discovery.

## Voice

- **Input:** on **Windows**, on-device **Whisper tiny.en (int8)** via
  `sherpa_onnx` ^2.0.4, recording 16 kHz mono WAV with `record` ^6.2.1
  (MediaFoundation) — `lib/services/chat_voice_input_whisper.dart`.
  Live testing Dec 11, 2026 proved the legacy Windows path
  (`speech_to_text_windows` -> SAPI 5 dictation) hears the mic but swaps
  words, so it was replaced. Tap the mic to start, tap again (or wait
  out the listen timeout) to stop and transcribe; there are no partial
  results, the transcript arrives once, final. Model files
  (`tiny.en-encoder.int8.onnx` ~12.9 MB, `tiny.en-decoder.int8.onnx`
  ~89.9 MB, `tiny.en-tokens.txt` ~0.8 MB) live in
  `<documents>/whisper/`; pre-provisioned files are used as-is,
  otherwise first use downloads `sherpa-onnx-whisper-tiny.en.tar.bz2`
  (~118 MB) from the sherpa-onnx `asr-models` GitHub release and
  extracts just those three files. That download is the only network
  use — no cloud STT, no audio leaves the machine. Other platforms keep
  `speech_to_text` ^7.5.0 (OS recognizer). If voice input is
  unavailable the mic button says so honestly ("Voice input isn't
  available on this machine — type instead.") and never fakes a
  transcript.
- **Output:** spoken replies go through `ChatVoiceManager`
  (`lib/services/chat_voices.dart`) — two voices, **Roscoe**
  (Kokoro `am_michael`, the best-graded American male voice) and
  **Roscoe (female)** (Kokoro `af_heart`, the only grade-A Kokoro
  voice), picked on the chat page and persisted. Engine rule:
  on-device neural **Kokoro** when its model assets are installed,
  else the existing `FlutterTtsVoiceSynthesizer` system TTS
  (`flutter_tts`) — never silent, and the header line always names
  the engine that is speaking. Full detail, including the honest
  limits (no Kokoro voice is documented as Southern; Roscoe's
  exact Muse-app voice is not portable; Windows Kokoro
  unverified; the package does not resolve in this sandbox — see
  `docs/voices.md`): `docs/voices.md`. A speaker toggle mutes
  spoken replies.
- `RECORD_AUDIO` was added to the Android manifest (on-device
  recognition, one command at a time, nothing recorded or uploaded).

## Seams

- **Classifier interface:** `ChatClassifierSource` (`modelAvailable`,
  `latestVerdict`, `modelName`) — the ML branch's models sit behind this;
  the harness reads the latest event's AI label through it. `AppState`
  exposes `aiModelAvailable` (true when the classifier loaded). With no
  model, the harness still works for app controls and says plainly what
  it can't do without the model ("AI model not loaded — status still works;
  classification needs the model.").
- **Action surface:** `ChatActionSurface` — the full settings surface
  through the AppState setters the UI calls. `AppStateChatSurface`
  (`lib/services/chat_harness_app.dart`) adapts AppState to it.
- **Home-page dock point:** `ChatHarnessButton(state: state)` on the
  Picture tab today (marked `CHAT HARNESS DOCK POINT`), mounted by the
  auto-connect home page later. Route: `ChatHarnessPage` via
  `MaterialPageRoute`.
- **Label file format:** JSONL, one record per line, fields
  `eventId`, `modelLabel`, `modelConfidence`, `correction`, `timestamp`,
  `source`. Files: `chat_labels.jsonl`, `chat_harness_state.json`
  (ignored nodes/links), `chat_autopilot_log.jsonl` — all under the app
  documents directory via `FileChatHarnessStore`
  (`lib/services/chat_harness_store.dart`); every method degrades to
  no-op/empty on I/O failure.
- **Autopilot seam:** `ChatAutopilot.evaluate({polling, disturbedLinks,
  driverCount})` runs on a 30 s timer, on page open, after any chat-driven
  change (the controller calls the page back through
  `onChatDrivenChange`), and on the rescan timer; `recentReport()`
  answers "what did you change?" with the last 5 entries.

## AppState changes in this branch

- **Persistence fix (pre-existing bug):** `AppSettings.toJson` /
  `applyJson` did not include `dipThreshold`, `wifiDipThresholdDb`,
  `pollInterval`, `confirmPolls`, `baselineWindow` — so threshold
  changes (even from the Settings screen) were lost on restart. All five
  are now persisted with the same clamps the Settings screen uses, and
  the Settings save path itself now clamps `dipThreshold` (3–12 dB) and
  `baselineWindow` (30–600 s) too — previously it saved them unclamped,
  so a Settings value of dip 20 / baseline 10 was silently rewritten
  on the next launch.
- **New setters** (same pattern as the CoT/ZMeta setters — mutate, save,
  notify): `setDipThreshold` (3–12), `setWifiDipThresholdDb` (3–12, also
  updates the Wi-Fi detector), `setConfirmPolls` (1–5),
  `setBaselineWindow` (30–600), `setPollInterval` (0.1–60),
  `setAlertsEnabled(bool)` (deterministic set-variant of `toggleAlerts`;
  deliberately NOT persisted — every launch starts armed),
  `setPhoneTierEnabled`, `setDeviceSignaturesEnabled`,
  `restoreGpsOrigin` (undoable GPS-origin restore), `aiModelAvailable`
  getter. All chat writes go through per-field setters — never
  `applySettings`, which stops polling and clears events/history/triage.

## Tests

`test/chat_harness_test.dart` (parser intents incl. ambiguous and
out-of-scope, Jev validation, every guard refusal, label flow + undo,
controller sessions incl. a full change-then-undo, plus the review-fix
groups: fetch voice/notifications end to end, ignore with uppercase
sim ids / real-format ` → ` link keys / Meshtastic `!` ids, deferred
detector replies, unignore confirm, negation, bare-ok confirm
rejection, label undo with an interleaved ack, undo-of-no-op,
partial-apply rollback, failed-store honesty, input queueing, and the
autopilot change callback),
`test/chat_autopilot_test.dart` (machine profile, settings bounds,
evaluate rules incl. the single-computed rescan target and the
other AI-managed settings, audit report incl. last-5 with >5 entries),
`test/chat_speech_test.dart` (serialized speaks, retry-once after
backoff), `test/chat_harness_page_test.dart` (page
send/reply/undo, mic-unavailable honesty, button navigation),
`test/chat_harness_app_state_test.dart` (setter clamps + persistence
round-trip + the alerts non-persistence rule + denied-permission
no-mutation),
`test/chat_harness_qwen_test.dart` (Qwen producer: model/rule-based
schema-compat, malformed-model-JSON rejection whole, fallback on
absent/failed/throwing engine, guards and confirms never reaching
the engine, prompt + schema + snapshot size/secrecy incl. the
unlabeled-radio address strip and the 64-char label cap, download
manager hash verification + download tests against a local server
(happy path, HTTP error, hash mismatch, short download, stall
timeout, cancel, dispose mid-download), engine timeout cancelling
the native request by id, one producer call per turn while a
confirm is pending, `run_dart` schema + this branch's
honest non-execution). The live model is NEVER downloaded or run
in tests — every engine is a fake.
Run serially: `flutter test --concurrency=1`.

## What remains unproven live

- No live mic proven — no on-device STT/TTS run done here; Windows
  speech is beta per pub.dev; mic availability is reported honestly at
  runtime.
- No live model run proven — the classifier seam reads the latest event's
  AI label; `aiModelAvailable` is new and untested against a live load.
- **No live Qwen inference proven — no on-device run of the 1.5B model
  has happened anywhere yet.** Unknowns, in order: (a) inference speed
  per turn on a real phone and a real Windows PC (CPU-only, 2048-token
  context); (b) whether `fllamaChat` reloads the ~1 GB model on every
  turn or keeps it resident, and what that costs in latency; (c) the
  940 MB first-run download on a real device (progress, interruption,
  resume — there is NO resume in v1, an interrupted download restarts);
  (d) Windows standalone behaviour — fllama PR #26 (still
  open, unmerged) reported an `Isolate.spawn` hang plus a
  downstream "no tokens produced" blocker on Flutter Windows
  standalone; the 1.5.1 CHANGELOG never mentions the fix, though
  the 1.5.1 source contains the equivalent pattern (unawaited
  helper-isolate spawn plus a 30 s startup timeout), so the
  substance is right — and the token-production report is
  unaddressed, and no Windows run has been done here to confirm
  either way. The first live run must be on-device, with
  timings recorded, before any speed claim is made.
- No on-device run of the app proven here — no APK or Windows build was
  run in this session; verification is `dart analyze` + unit/widget tests.
- Android device-model identification is NOT available in-tree (no
  device-info plugin); the machine profile records OS + tier only.
- Autopilot tuning rules never exercised against live link health or load.
- **Vision layer (Dec 9, 2026) — integrated but untested live.** The
  chat can answer "what do you see" from the vision layer
  (see `docs/vision-layer.md`): OAK bridge feed, RF-DETR detector
  seam, UVC discovery seam + unavailable fallback (no discovery
  runs tonight), person boundary. No live OAK run, no live
  detector run, no live UVC discovery here — and no verified
  in-app RF-DETR runtime exists for Flutter yet (the seam is honest
  about that). `flutter_ffi_uvc` is blocked: not in the offline pub
  cache, pub.dev unreachable from this build machine.
- **"Jev" = JSON structured-output layer is an unconfirmed working name**
  — needs Jeremy's confirmation at review.
