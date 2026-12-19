# Outride ML Scope Note — drone-type classifier + noise filter

Branch: `feature/ml-drone-type-noise-filter` (from v0.32.0, `04c4cb0`).
Status: **experimental / synthetic-trained, integrated-but-untested.**
Runtime: pure-Dart `TinyMlp` (`lib/services/tiny_ml.dart`), sklearn
`MLPClassifier` trained in Python, exported as JSON — the decided
runtime in `docs/ml_build_contract.md` §1. No new dependency, no
TFLite, no ONNX. The Dart wiring (extractors, model loading, merger
gating, UI) landed with the models in `5ce5688` and is covered by
`test/drone_type_classifier_test.dart`, `test/noise_filter_test.dart`,
and `test/ml_merger_test.dart`; this note covers the two trained
models and their measured results.

## What was built

| Artifact | File |
|---|---|
| Drone-type trainer | `tools/train_drone_type_clf.py` (seed 11) |
| Noise-filter trainer | `tools/train_noise_filter.py` (seed 13) |
| Drone-type model | `assets/models/drone_type_clf.json` (14 features, 14→24→12→4) |
| Noise-filter model | `assets/models/noise_filter.json` (10 features, 10→24→12→1) |
| Drone-type golden | `test/drone_type_golden.json` |
| Noise-filter golden | `test/noise_filter_golden.json` |

Both trainers follow the `tools/train_disturbance_clf.py` pattern:
seeded deterministic generators, stratified 80/20 train/holdout
split, `StandardScaler` + `MLPClassifier(hidden_layer_sizes=(24, 12),
activation="relu", max_iter=800, random_state=<seed>)`, model JSON +
golden JSON in the exact `TinyMlp` format (`feature_names, classes,
scaler_mean, scaler_scale, layers[{W, b}], holdout_accuracy`).

## What each model trained on

**Synthetic dip-series events only. No public dataset was
downloaded and none was used as training data.**

Why (researcher evidence, 2026-12-09): every public drone-RF dataset
checked is raw I/Q (or spectrograms) of the drone's OWN control/video
link, and Outride has no I/Q input — only per-link dip time series.
Checked sets: DroneRF (CC BY 4.0, 3 consumer drones, lab, ~43 GB),
DroneDetect (license unverified, ~66 GB I/Q), Noisy Drone RF (Kaggle,
license unverified — explicit noise class + SNR sweep, the best
benchmark for the noise *concept*, but still I/Q), CardRF, RFUAV
(~1.3 TB), CageDroneRF (gated, CC BY-NC-SA), DRFF-R2 (DOI 404, in
press). None contains the threat focus (Group 2–3 / Geran-Shahed).
Public sets are future **offline-benchmark** options only (see
"Live data needed" below), never training data for the shipped models.

**No rotor-frequency claim.** The poll cadence is seconds, so blade /
rotor-frequency modulation is NOT observable in the dip series and no
feature claims it. `local_peaks` counts ENVELOPE-level humps
(seconds apart), not rotor cycles.

Shared generator discipline (both trainers): threshold
`thr ~ U(4, 10)`, sample rate 4 Hz, mesh links `~ U[2, 40]`,
`cross_driver = (simul > 1 and U < 0.35)` — the same ranges as
`train_disturbance_clf.py`. Full ranges are documented in each
trainer's header; the summary below is the contract record.

### Drone-type classifier — 16,000 events (4,000 per class)

- **FIXED_WING** — duration U(1.0, 4.0) s; peak U(2.5, 5.0)×thr;
  single Gaussian, peak position U(0.2, 0.8), width U(0.15, 0.35)×n,
  rise/fall asymmetry U(0.6, 1.6); simul U{2, 6}; size L 80% / M 20%.
- **ONE_WAY_ATTACK** — duration U(4.0, 15.0) s; peak U(2.0, 4.5)×thr;
  rise → flat top at peak ±10% → fall (rise/fall fractions U(0.1, 0.3)
  each); simul U{2, 5}; size L 85% / M 15%.
- **SMALL_ROTOR** — duration U(1.5, 6.0) s; peak U(1.3, 2.5)×thr;
  envelope of 2–4 Gaussian humps (widths U(0.08, 0.2)×n, heights
  U(0.6, 1.0)×peak); noise σ 0.25×thr (jittery) + 0–2 single-sample
  dropouts to 0–30% (body-shadow analogue); simul U{1, 3};
  size S 80% / M 20%.
- **UNKNOWN** — three sub-families mixed 1/3 each: (a) weak-short
  single peak, peak U(1.05, 1.4)×thr, duration U(0.5, 2.0) s;
  (b) single-link flicker, telegraph on/off blocks of 1–8 samples,
  peak U(1.05, 1.6)×thr, duration U(1.0, 5.0) s; (c) very short
  spike, peak U(1.1, 2.0)×thr, duration U(0.5, 1.2) s;
  simul 1 (85%) / 2 (15%); size uniform S/M/L (no size signal —
  that is the point).

Features (14, contract §2 order): the shared base 10 (identical
definitions to `extractDisturbanceFeatures`) + `rise_fall_asymmetry`
(samples start→peak inclusive ÷ samples peak→end inclusive),
`peak_width_half` (# samples ≥ 0.5×peak ÷ n), `local_peaks`
(min(# local maxima ≥ 0.6×peak, 5) ÷ 5 — a near-peak DWELL proxy,
not a plateau counter: a local maximum must strictly exceed its
left neighbour, and the ONE_WAY_ATTACK flat top is jitter, not a
plateau, so it averages 0.993 and saturates at 1.0 in ~97% of
events; the model learned the real distribution),
`size_numeric` (S→0, M→0.5, L→1.0). The classes are size/speed/shape
CLASSES, never identifications of a specific airframe; the app shows
them with confidence + EST + "(synthetic-trained)", and a top
probability < 0.55 is forced to UNKNOWN (Dart-side gate).

### Noise filter — 12,000 events (6,000 SIGNAL + 6,000 NOISE)

- **NOISE** — sine flicker / random bursts / chirp (mixed 1/3 each,
  same pattern discipline as `train_disturbance_clf.gen_interference`
  with the peak cap lowered); duration U(1.0, 25.0) s; peak
  U(1.05, 2.0)×thr (barely above threshold); noise σ 0.25×thr
  (high CV by design); simul 1 link ALWAYS, cross_driver = 0.
- **SIGNAL** — 4,500 drone-class events (1,500 each of FIXED_WING /
  ONE_WAY_ATTACK / SMALL_ROTOR, generators imported from
  `train_drone_type_clf.py`) + 750 PASSING + 750 LINGERING-style
  events (generators imported from `train_disturbance_clf.py`) —
  a 75% drone-class / 25% sustained mix.

Features (10, contract §2 order): `peak_over_threshold`,
`log_duration`, `frac_above`, `cv`, `log_simul_links`,
`cross_driver`, `via_variance`, `rise_fall_asymmetry`,
`pre_std_over_threshold`, `direction_rise`.

Honesty note on the last two: `direction_rise` and `via_variance`
are assigned UNIFORMLY AT RANDOM (50/50, independent of class) in
the synthetic corpus — there is no evidence for a class-conditional
distribution of either field, and inventing one would teach the model
a fake correlation. The model therefore learns ~zero weight on both;
they are carried so the Dart extractor computes them from real runtime
values and a future live-data retrain can use them honestly.

Binary-output note: sklearn sorts the labels, so the shipped classes
are `["NOISE", "SIGNAL"]` and the single logistic output models
P(SIGNAL). P(noise) = 1 − P(SIGNAL); `TinyMlp.predictProbs` applies
exactly that mapping, and the golden JSON records the full two-class
probability vector.

## Measured held-out results (synthetic holdout only)

Split: stratified 80/20, fixed seeds (11 / 13). **Synthetic holdout
accuracy does NOT establish field accuracy.** These numbers measure
how well the model separates the generators from each other — the
generators and the model share the same assumptions, so good numbers
here are a consistency check, not a field claim.

### Drone-type classifier — holdout accuracy 0.969 (n = 3,200)

| Class | Precision | Recall | Support |
|---|---|---|---|
| FIXED_WING | 0.995 | 0.985 | 800 |
| ONE_WAY_ATTACK | 1.000 | 0.998 | 800 |
| SMALL_ROTOR | 0.953 | 0.922 | 800 |
| UNKNOWN | 0.929 | 0.971 | 800 |

Confusion (rows = true, cols = pred FIXED_WING / ONE_WAY_ATTACK /
SMALL_ROTOR / UNKNOWN):

| | FW | OWA | SR | UNK |
|---|---|---|---|---|
| FIXED_WING | 788 | 0 | 11 | 1 |
| ONE_WAY_ATTACK | 0 | 798 | 2 | 0 |
| SMALL_ROTOR | 4 | 0 | 738 | 58 |
| UNKNOWN | 0 | 0 | 23 | 777 |

Weakest class: **SMALL_ROTOR recall 0.922** — 58 of 800 true
SMALL_ROTOR events are called UNKNOWN. Cause (by construction):
the jittery multi-peak SMALL_ROTOR envelope overlaps the UNKNOWN
flicker sub-family; the model fails toward UNKNOWN, which is the
safe direction (an ambiguous event gets no confident type label
rather than a wrong one). UNKNOWN precision 0.929 has the same
cause in reverse (23 SMALL_ROTOR + 1 FIXED_WING predicted UNKNOWN).
FIXED_WING and ONE_WAY_ATTACK are near-perfect only because their
generators are the most separated (deep peak + long/flat shape) —
that separation is a property of the synthetic ranges, not evidence
about real airframes.

### Noise filter — holdout accuracy 0.971 (n = 2,400)

| Class | Precision | Recall | Support |
|---|---|---|---|
| SIGNAL | 0.988 | 0.953 | 1,200 |
| NOISE | 0.955 | 0.988 | 1,200 |

Confusion (rows = true, cols = pred SIGNAL / NOISE):

| | SIGNAL | NOISE |
|---|---|---|
| SIGNAL | 1,144 | 56 |
| NOISE | 14 | 1,186 |

The load-bearing number is the **56 / 1,200 (4.7%) of true SIGNAL
events flagged as NOISE** — on live data that would mean ~1 in 21
real events carries the LIKELY NOISE flag (displayed, ML upgrade
withheld; the alert itself is NEVER dropped and confidence is never
lowered below the RF baseline, so the cost is a spurious flag, not a
missed alert). Only 14 / 1,200 (1.2%) of true NOISE is missed. The
flag threshold (noiseScore ≥ 0.50) and the 4.7% false-noise rate are
synthetic-corpus numbers; the live false-flag rate is unmeasured
and must be re-measured on labeled live events before anyone trusts
the flag rate.

## Model cards (four-item standard, `docs/tinyml_boundary.md`)

### Drone-type classifier (`drone_type_clf.json`)

- (a) Training domain: **synthetic only** — 16,000 parameterized
  dip-series events (seed 11, ranges above). No live data, no public
  dataset.
- (b) Test domain: **synthetic holdout only** (stratified 80/20,
  n = 3,200). Deployment match: **no** — unvalidated on real field
  data. Synthetic accuracy does NOT establish field accuracy.
- (c) Quantization delta: **none** — the model runs float in Dart;
  no INT8 build exists.
- (d) Latency + memory: 712 parameters; model JSON 17,110 bytes
  (~5.7 KB of float64 weights). Measured on this Linux VM with the
  real Dart `TinyMlp` kernel (Dart JIT, 20,000 inferences):
  **5.19 µs per inference**. Reproduce with
  `dart tools/ml_latency_bench.dart` (1,000-inference warmup, then
  20,000 timed runs per model); re-runs on this VM read 7–10 µs,
  so treat the figure as order-of-magnitude (JIT/load-dependent),
  not exact. Not measured on a phone; by FLOPs
  (672 multiply-adds) it is expected sub-millisecond on the phone
  tier, same order as the shipped disturbance classifier. No on-node
  deployment is attempted or claimed.

### Noise filter (`noise_filter.json`)

- (a) Training domain: **synthetic only** — 12,000 parameterized
  dip-series events (seed 13, ranges above). No live data, no public
  dataset.
- (b) Test domain: **synthetic holdout only** (stratified 80/20,
  n = 2,400). Deployment match: **no** — unvalidated on real field
  data. Synthetic accuracy does NOT establish field accuracy.
- (c) Quantization delta: **none** — the model runs float in Dart;
  no INT8 build exists.
- (d) Latency + memory: 577 parameters; model JSON 13,990 bytes
  (~4.6 KB of float64 weights). Measured on this Linux VM with the
  real Dart `TinyMlp` kernel (Dart JIT, 20,000 inferences):
  **2.77 µs per inference**. Reproduce with
  `dart tools/ml_latency_bench.dart` (same method as the drone-type
  card); re-runs on this VM read 5–6.5 µs, so treat the figure as
  order-of-magnitude (JIT/load-dependent), not exact. Not measured
  on a phone; expected sub-millisecond on the phone tier by FLOPs
  (540 multiply-adds). No on-node deployment is attempted or claimed.

## Reproducibility

Re-running either trainer from clean reproduces the shipped corpus,
split, and weights **bit-for-bit** on this machine (max |W| and
scaler difference 0.0 across two runs; holdout accuracy 0.969 /
0.971 both runs). Stated tolerance for other machines: holdout
accuracy within 0.002, golden probabilities within 1e-4 (BLAS
threading can move the last float bits). The Dart golden tests check
to 1e-6 against the SHIPPED weights file, not against a re-run.
Verified here: the real Dart `TinyMlp` kernel reproduces both golden
vectors to < 1e-15 (drone-type max diff 9.2e-16, noise max diff
3.3e-16), and an independent Python re-implementation of the forward
pass matches the golden probabilities to ~1e-16.

Golden vectors are deliberately near-boundary, not textbook: the
drone-type golden is an ambiguous event (probs ≈ [0, 0, 0.109,
0.891] → UNKNOWN) and the noise golden is borderline (probs ≈
[0.756, 0.244] → NOISE), so the golden tests exercise the kernel
arithmetic instead of a saturated softmax/logistic.

## What is unproven live

- Everything about field performance: no labeled live crossing of
  any drone type has ever been run through either model. The
  0.969 / 0.971 numbers are generator-separation scores.
- Whether real Group 2–3 / Geran-Shahed crossings produce dip
  series inside the synthetic ranges at all (crossing speed,
  shadow depth, multi-link spread, and the size estimate's S/M/L
  mapping are all assumed, not measured).
- Whether the SMALL_ROTOR ↔ UNKNOWN confusion (7.8% of SMALL_ROTOR
  → UNKNOWN on synthetic data) is better or worse live; the
  boundary between "jittery small rotor" and "flicker" is exactly
  where real interference lives.
- The live false-flag rate of the noise filter (4.7% synthetic)
  and whether the 0.50 flag threshold is the right operating point
  on real data.
- The `direction_rise` / `via_variance` features carry no signal
  in the synthetic corpus (uniform random by design); their live
  distributions are unknown.
- Latency on a real phone (measured on a Linux VM only, see the
  model cards).
- The Dart wiring (extractors, 0.55 confidence gate, merger gating,
  LIKELY NOISE display) landed in `5ce5688` and is covered by the
  `test/drone_type_classifier_test.dart`,
  `test/noise_filter_test.dart`, and `test/ml_merger_test.dart`
  suites — but it is integrated-but-untested LIVE: no real crossing
  has ever run through it on hardware.

## What live data collection would be needed to make it real

1. **Labeled crossings with ground truth, per-link dip series
   logged**: known drone type (or at least known size/speed class),
   known flight path relative to the mesh, and the closed event's
   dip series from `history[linkKey]` exactly as `_classifyEvent`
   sees it — including threshold, duration, simulLinks,
   crossDriver, meshLinks, sizeEstimate, direction, and viaVariance.
   Without the per-link series, no feature can be recomputed and no
   retrain is possible.
2. **Known noise events, labeled at collection time**: interference
   sources the deployment actually sees (Wi-Fi / microwave /
   multipath flicker, other RF activity), logged with the same
   fields, so the NOISE family stops being three invented patterns.
3. **Negative / ambiguous captures**: weak single-link flickers and
   short spikes that the tripwire closes but no drone was present
   for — the UNKNOWN class can only be grounded by events that
   really were ambiguous.
4. **Offline benchmark against the public sets** (DroneRF,
   DroneDetect, Noisy Drone RF, RFUAV, CageDroneRF, DRFF-R2): only
   as a *benchmark* — they are I/Q of the drone's own link, so they
   cannot train a dip-series model, but a dip-series extracted from
   a controlled replay (if the set's metadata allows it) could test
   whether the feature space separates real drone classes at all.
   Any such use needs a license check per set first (several are
   unverified or gated, above).
5. **Retrain + re-evaluate on the live corpus** with the same
   trainers (seeds, split, and golden-vector discipline unchanged),
   then re-measure the model cards — especially the live
   false-flag rate and the SMALL_ROTOR recall — before any claim
   about field performance is made. Until then, both models stay
   labeled experimental / synthetic-trained, corroboration-only,
   never detection authority.
