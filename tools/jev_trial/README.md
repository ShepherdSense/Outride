# Jev trial (EXPERIMENTAL, shadow mode only, default OFF)

A local decision-model trial for the chat harness: when the
deterministic rule parser returns `ParsedUnknown`, a small
decision head may *score* what the operator probably meant —
Choice / Score / Noul — and the result is **logged only**.
Nothing actuates. There is no code path from a decider answer
to an executed action in this build (`DeciderChatProducer`
always returns the original unknown; see
`lib/services/chat_decider.dart`).

## Architecture and provenance

- **NanoJev architecture pattern** (MIT pipeline): frozen small
  backbone + trained decision head + typed questions. The
  pipeline here is reimplemented for Outride; no upstream code
  or checkpoint is vendored.
- **Backbone (US-origin only, Jeremy 2026-12-15; no
  Chinese-origin model): DeBERTa-v3-large** — Microsoft (US),
  MIT, 435M bidirectional encoder, frozen. Small-but-mighty:
  classification is an encoder's job (GLUE 91.37 at release),
  ~0.87 GB bf16, trivial on the Alien RTX 4050. We train our
  own head on Outride labels. The upstream **games checkpoint
  is never used** — wrong domain, wrong labels, not ours.
  Alternates wired in the same trainer: `granite350`
  (IBM Granite 4.0-350M-base, US, Apache-2.0, 352M decoder,
  ~15T training tokens) and `olmo2` (Allen Institute for AI,
  Seattle, Apache-2.0, named 1B / 1.48B actual, fully open
  training data — provenance-first comparator, ~3 GB bf16).
  Rejected: Gemma 3 1B (Google US but Gemma Terms, gated, not
  Apache/MIT), Llama 3.2 1B (Meta US but Community License,
  gated), Phi-4-mini (Microsoft US, MIT, but 3.8B — not
  small), ModernBERT-large / Laya backbone (Apache-2.0, 395M,
  but Answer.AI (US) + LightOn (Paris) co-developed — not
  purely American-origin).
- **Laya comparator** (`laya_compare.py`): same held-out set,
  same questions, scored side by side when a Laya endpoint is
  provided. Without one it prints `NOT RUN`, never a guess.
- **AnyJev calibration audit pattern** (`audit_calibration.py`):
  ECE, margin/threshold precision-recall, candidate order-flip
  check, and a shadow-log audit asserting `would_execute` is
  false on every entry.
- **Hermes patterns**: shadow mode, fail-open (hub down/slow/
  malformed = deterministic reply), pre-rules (guards,
  confirmations, and known commands never reach the decider).

## Pipeline

```sh
python3 generate_data.py        # parser-corpus templates + sim states
python3 train_head.py           # hash backbone (CPU smoke / floor)
python3 train_head.py --backbone deberta --out checkpoint.pt # hub, GPU
python3 train_head.py --backbone granite350 --out checkpoint.pt # alt
python3 serve_shim.py           # 127.0.0.1:8791 /v1/systemone
python3 audit_calibration.py    # ECE + thresholds (+ --endpoint order-flip)
python3 laya_compare.py         # vs Laya (--laya-url) + baselines
python3 -m unittest test_jev_trial
```

Data: paraphrase templates the rule parser does *not* already
catch (independent review 2026-12-15 checked all 213 base +
setting templates, with generation prefixes, against
`ChatIntentParser`: 0 caught — earlier templates included 9
parser-caught base phrases and canonical "switch X on" setting
forms the decider would never see), ambient-speech negatives
(talking to Cooper / the printer / the room), bool-setting
toggles named in the operator's words, randomized coarse sim
states. Train/val/test split is by template family — held-out
phrasings measure paraphrase generalization, not memorization,
with two honest caveats: setting names appear in both splits
(the app only offers a setting when named, so that part is
realistic), and addressedness labels are synthetic (commands
randomly 1–2, ambient 0), so noul/score metrics are easier
than real speech. `generate_data.py` parses the Dart setting
specs and fails if the Python label space drifts.

Labels (64): 14 base intents incl. `none_of_these`, plus on/off
for 25 bool settings. Never labels, never candidates:
`run_dart`, `chat`, secret/trust settings (`arcgis_api_key`,
`trusted_sources`, identity/endpoint registries), simulated
mode, and every string/int/double setting (choice-only head;
value extraction stays with the parser).

## App wiring

- Toggle in the chat page header: **EXPERIMENTAL — Jev shadow
  decider**, default OFF, persisted, human-tap only (not in
  `chatSettingSpecs`; voice/chat/decider cannot flip it). It
  cannot be pre-armed ON in a build with no usable hub.
- Hub URL via build define `OUTRIDE_JEV_HUB_URL` (empty default
  = no hub = rules only). Only loopback / RFC1918 LAN / `.local`
  http URLs are accepted; public URLs are refused, not dialed,
  and redirects are never followed (a LAN 3xx cannot bounce
  operator words off-LAN). The shim likewise refuses
  `0.0.0.0`/public binds in code. There is no auth on the LAN
  shim — any LAN device can query it; it actuates nothing and
  logs nothing server-side, but do not bind it on a network you
  do not trust.
- Shadow entries append to `chat_jev_shadow_log.jsonl` in the
  app documents dir: input, verdict, choice, probability,
  margin, noul, score, would-need-confirm, explicit-intent,
  `would_execute: false`.
- Platform split: see `docs/jev-architecture-split.md`. Short
  version: model sidecar only on the Windows hub; phone/EUD is
  a thin LAN client at most, deterministic rules offline.

## Honest limits (measured, hash backbone, 2026-12-15)

Synthetic template data, held-out phrasing families:

- choice accuracy **0.07** (offered-candidate accuracy same),
  noul accuracy **0.85**, ECE **0.37** after temperature scaling.
- At the app shadow thresholds, would-act precision **0.0**
  (0 TP / 357 FP on test). The audit now mirrors the app
  verdict exactly — probabilities renormalized over the
  candidates offered for that input, explicit-intent gate
  included; the earlier 95 FP figure scored full-label
  probabilities and understated how often this head would
  have proposed acting. **This head must never actuate.**
  That is the audit working as intended, not a bug to tune away
  on synthetic data.
- The hash backbone has no semantics: unseen phrasing = unseen
  tokens. The DeBERTa-v3-large frozen backbone is the actual
  trial; it has **not been run yet** (needs the hub + weights —
  `train_head.py --backbone deberta` downloads them from
  Hugging Face unless `--local-files-only`), there is **no
  real-backbone serving path yet** (`serve_shim.py` serves the
  hash checkpoint only),
  and Laya comparison has **not been run** (no endpoint
  provided).
- Synthetic templates are not operator speech. Real gate data
  is the shadow log from actual use, labeled after the fact.
  Actuation is a separate, future decision requiring: shadow
  precision at threshold near-perfect on real logs, order-flip
  rate ~0, calibration ECE small, and Jeremy's explicit call.
  Confirm-first and explicit-intent gates stay regardless.
