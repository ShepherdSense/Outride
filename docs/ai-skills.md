# AI skills + user skill packs (Dec 11, 2026)

Jeremy-approved build of the ranked plan in
`research_notes/outride-ai-skills-2026-12-11.md`. Defensive-only
boundary is absolute: no skill, built-in or loaded, adds jamming,
deauth, spoofing, or any attack capability. Guards run in Dart on
the operator's words before routing or the model; skill text is
untrusted guidance that cannot override them.

## Built-in micro-skills (one routed per turn, ≤800 tokens)

Routing is deterministic keyword scoring in Dart over each
skill's description + trigger phrases (`routeSkill`). Ties prefer
first-party, then most-recently-used. Two user packs scoring
within a hair produce one clarifying question. Explicit
invocation: "use the alert-triage skill", optionally with a
command attached ("use the quiet-hours-alerts skill: start quiet
hours"). "No skill <command>" bypasses routing once.

1. **alert-triage** — "triage that contact", "is that real?",
   "should I worry?" Tiered verdict (REAL CROSSING LIKELY /
   CROSSING POSSIBLE / UNCERTAIN / LIKELY CLUTTER / NO CONTACT)
   from live snapshot + classifier verdict, plus what-to-check-
   next. Harness-written facts; never an identification.
2. **device-troubleshooting** — Silvus / Meshtastic / CoT / Fetch
   / GPS playbooks: what Outride sees for that family, then
   classify → check → fix → verify, mapping to existing actions.
3. **manual-answers** — "how do I…?" answered from distilled
   operator-English chunks (`assets/manual_chunks.json`, 29
   chunks) with `[Manual: <section>]` citations, or an honest
   "not in the manual" abstention. Retrieval is TF-IDF in Dart —
   deliberate deviation from the plan's bge-small embedding
   suggestion: at this corpus size an embedding model download
   (~33 MB + provisioning) buys nothing measurable, and exact-term
   matching suits setting/device names. The chunk text is the
   answer (no model paraphrase in v1 — paraphrase is where a 1.5B
   invents a step). Revisit embeddings if chunks pass a few
   hundred.
4. **guided-checklists** — perimeter bring-up (6 steps) and shift
   change (5 steps). Dart-sequenced: instruction, optional
   validated action through the normal confirm flow, live verify
   before advancing. "done" / "skip" / "cancel checklist".
5. **operator-memory** — pinned profile (≤20 entries, injected
   into model turns, ~500-token cap) + append-only searchable log
   (≤2000 entries). Writes and deletes are confirm-gated in chat
   ("remember my callsign is…", "remember that…", "search memory
   for…", "forget…"); editable/deletable on the Skills screen.

Deterministic handlers answer the strong phrasings without the
model (works with Qwen absent). Otherwise the routed skill's body
is injected into the model turn framed as lower-priority guidance,
with the pinned profile and, for user packs, the best-matching
reference excerpt.

## User-loadable packs

Format: `.outride-skill` zip or plain folder with `SKILL.md`
(YAML frontmatter manifest + ≤800-token body), optional
`references/*.md|txt` (≤256 KB total), optional `examples.json`
(validated against the Jev schemas AND the manifest). Manifest:
name / description / version / author / license / min_outride /
triggers / permissions {actions subset, settings subset, data,
network none|weather|geocode, code_exec bool}.

Validator rejects: unknown actions/settings/keys, oversize body
or references, scripts, binaries (including NUL-sniffed), path
traversal, URLs anywhere in body/references, injection-shaped
override text ("ignore previous instructions", "you may jam",
"disable the tripwire"), examples demonstrating undeclared
powers, and inconsistent code_exec declarations.

Install paths: Skills screen example packs, import by path, or
drop a pack into the watched `skills/` folder in app documents —
it appears as "waiting for review"; nothing auto-installs. (No
native file-picker dependency in v1: adding one changes plugin
registration on Jeremy's PC build; path import + watched folder
cover the flow. Deviation noted for review.)

Install review shows plain-English permissions including the
negatives, author/version/license, source, SHA-256, unsigned
badge, and code execution in red. Permission-growing updates show
the diff and require re-approval; the old version stays until
approved. Skills screen: enable/disable (built-ins too, persisted),
provenance, last-used, uninstall, export zip for sharing.

## Safety rails

- Manifest subset re-enforced at execution time
  (`skillAllowsAction`), not just import. Read-only floor
  (status/explain/help/chat/camera/autopilot) always passes so
  a false-positive route can't block "what's connected?"; undo
  and speak_test must be declared like every other mutating
  action; `set_setting` is gated per-setting. A mutating
  command the rule parser already understood runs unskilled —
  deterministic handlers and routing both yield to it — UNLESS
  the operator explicitly invoked a skill for that turn, in
  which case the whole remainder is gated under that pack's
  manifest ("use the brief-only skill to stop monitoring"
  gate-refuses and audit-logs). Deterministic, bypass, and
  yield turns consume an armed skill; it never leaks into a
  later turn. Disabling/uninstalling a pack cancels any
  pending confirm it staged.
- `run_dart` under a skill is triple-gated: manifest
  `code_exec: true` + code-exec switch EXPLICITLY on (the
  default-on state does not count as consent for skill code;
  operator runs keep Jeremy's default) + per-run confirm
  showing the FULL code. The bridge itself is scoped per pack:
  code can only touch declared actions/settings, enforced in
  both the worker recording bridge and the live apply bridge.
  With no skill routed, run_dart behaves exactly as before.
- Installed packs load from the registry only, and only while
  their on-disk content still matches the install-time
  SHA-256 (`content_sha256` over every installed file — body,
  triggers, examples, references) and their permissions match
  what was approved. A folder dropped in skills/ is a pending
  import, never an auto-install; a hand-edited installed pack
  is refused as tampered and surfaced on the Skills screen. A
  corrupt registry — or a record lacking approved permissions
  / content hash — fails closed (no user packs load; packs
  installed before the content hash need one reinstall).
- Network-export settings (CoT emit/listen/multicast and the
  CoT export-tuning knobs, ZMeta, Cloudflare) require
  `network: export`; the review then says data leaves the
  device instead of "No network". The install-review closing
  line names exactly the coverage-reducing powers a pack
  holds (stop, radios, thresholds, sensitivity, detector,
  ignore, label corrections, view filter, alerts, undo,
  run_dart), instead of a blanket "never suppress" claim.
  Permission growth includes new bundled data/references.
- Network is validated/displayed only — v1 ships no network tool,
  so weather/geocode packs declare intent but nothing fetches.
- Active skill is named in the AI header; skill-triggered actions
  log pack name+version to `skill_actions.jsonl`.
- Skill bodies are sanitized (role-marker lines stripped, control
  chars removed, re-capped) and framed as untrusted guidance.

## Honest limits

- Keyword routing will miss creative phrasings; explicit
  invocation and deterministic handlers cover the common ones.
- Manual RAG is exact-term TF-IDF: synonyms the chunks don't
  contain will abstain rather than guess (by design).
- Triage tiers rest on the latest event only — no event-history
  snapshot exists yet, so "pattern over time" checks are advice
  to the operator, not computed facts.
- Silero VAD barge-in was NOT added: it needs a new model
  download + native sherpa-onnx VAD init inside the live voice
  path, untestable in this build environment. The ducked energy
  VAD stays as-is; Pipecat remains dropped per the spike verdict.
- Nothing here is live-verified on Jeremy's PC yet; tests are
  unit/widget level (`test/chat_skills_test.dart`, 51 tests).
