#!/usr/bin/env python3
"""Train Outride's embedded false-alarm / noise filter.

A SMALL, task-oriented neural network — not an LLM. It takes 10 numeric
features describing one closed radio disturbance event and returns
P(noise) for the binary classes:

    SIGNAL   a real crossing / presence event (drone classes + sustained
             PASSING / LINGERING-style events)
    NOISE    RF flicker / interference (sine flicker, random bursts,
             chirp — single-link, short, barely above threshold, high CV)

EFFECT (contract §3b): the flag is DISPLAYED ("LIKELY NOISE — check
before acting") and withholds ALL ML upgrade weight for that event.
It NEVER lowers displayed confidence below the RF baseline, NEVER
drops the alert, NEVER suppresses a voice/push notification.

Training data is SYNTHETIC: generated from parameterized dip-series
models, so the flag is a heuristic shown with the tripwire data
intact, never a verdict. Synthetic holdout accuracy does NOT
establish field accuracy; no real-data validation loop exists yet
(see docs/tinyml_boundary.md and docs/outride_ml_scope.md).

WHY SYNTHETIC — NO PUBLIC DATASET FITS (researcher evidence,
2026-12-09): every public drone-RF dataset checked is raw I/Q (or
spectrograms) of the drone's OWN control/video link — DroneRF
(CC BY 4.0, 3 consumer drones, lab, ~43 GB), DroneDetect (license
unverified, ~66 GB I/Q), Noisy Drone RF (Kaggle, license
unverified, explicit noise class + SNR sweep — the best benchmark
for the noise CONCEPT, but still I/Q, not dip series), RFUAV
(~1.3 TB), CageDroneRF (gated, CC BY-NC-SA), DRFF-R2 (DOI 404,
in press). Outride has no I/Q input — only per-link dip time
series — and none contains the threat focus (Group 2-3 /
Geran-Shahed). No public dataset was downloaded for this build.
Public sets are listed in docs/outride_ml_scope.md as future
OFFLINE-BENCHMARK options only, never as training data.

NO ROTOR-FREQUENCY CLAIM: the poll cadence is seconds, so blade /
rotor-frequency modulation is NOT observable in the dip series and
no feature here claims it.

The feature function below is mirrored EXACTLY in
lib/services/noise_filter.dart (Flutter builder). A golden test
vector is exported to test/noise_filter_golden.json so the Dart
inference kernel is verified numerically against this script.

BINARY-OUTPUT NOTE (TinyMlp contract): sklearn sorts the class
labels, so clf.classes_ is ["NOISE", "SIGNAL"] and the single
logistic output of the exported MLP models P(SIGNAL) — the second
class. P(noise) = 1 - P(SIGNAL). The Dart wrapper reads
probs["NOISE"] from TinyMlp.predictProbs, which applies exactly
that mapping; the golden JSON below records the full two-class
probability vector so the Dart test checks both entries.

Output: assets/models/noise_filter.json (weights + scaler + metadata)
Requires: scikit-learn, numpy  (see ~/workspace/.mlvenv)

------------------------------------------------------------------------
GENERATOR PARAMETER RANGES (per class; all seeded, deterministic)

Shared: threshold thr ~ U(4, 10) (same range as
train_disturbance_clf.py); sample rate 4 Hz (n = dur * 4 samples);
mesh links ~ U[2, 40].

NOISE — the interference family, reusing the pattern discipline of
train_disturbance_clf.py gen_interference but capped at
barely-above-threshold peaks and forced single-link:
  duration  U(1.0, 25.0) s (short)
  peak      U(1.05, 2.0) * thr (barely above threshold)
  pattern   mixed 1/3 each:
            sine flicker  f U(0.5, 3.0) cycles/event, random phase,
                          amplitude jitter U(0.4, 1.0)
            random bursts  telegraph on/off blocks of 1-8 samples,
                          on-level U(0.7, 1.0) * peak, off-level
                          U(0.0, 0.25) * peak
            chirp         flicker frequency sweeps U(0.3, 1.0) ->
                          U(2.0, 4.0) cycles/event
  noise     additive Gaussian sigma 0.25 * thr (high CV by design)
  simul     1 link ALWAYS (single-link), cross_driver = 0

SIGNAL — three drone classes (generators imported from
train_drone_type_clf.py: FIXED_WING / ONE_WAY_ATTACK /
SMALL_ROTOR, 1500 each) + sustained PASSING / LINGERING-style
events (generators imported from train_disturbance_clf.py,
750 each). SIGNAL therefore spans the full range of real-event
shapes the tripwire can close: fast deep crossings, long steady
crossings, jittery multi-peak crossings, brief transients, and
long loiters.

DIRECTION / VIA_VARIANCE HONESTY: `direction_rise` (1 if the
event direction is 'rise') and `via_variance` (0/1) are assigned
UNIFORMLY AT RANDOM (50/50, independent of class) in this
synthetic corpus — there is no evidence for a class-conditional
distribution of either field, and inventing one would teach the
model a fake correlation. The model therefore learns ~zero weight
on both features; they are carried in the feature vector so the
Dart extractor computes them from real runtime values and a
future live-data retrain can use them honestly.

Everything stays SEEDED and deterministic: SEED = 13 drives the
global `random` / `numpy` streams, so re-running this script
reproduces the shipped corpus, split, and weights (modulo
sklearn/BLAS threading noise — see the reproducibility note in
main()).
"""
import json
import math
import os
import random
import sys
from datetime import datetime, timezone

import numpy as np
from sklearn.metrics import classification_report, confusion_matrix
from sklearn.model_selection import train_test_split
from sklearn.neural_network import MLPClassifier
from sklearn.preprocessing import StandardScaler

# Import the sibling trainers' generators (same directory as this
# file) — one source of truth for the event shapes, not a copy.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import train_disturbance_clf as _dist  # noqa: E402
import train_drone_type_clf as _dtype  # noqa: E402

SEED = 13  # deterministic corpus/split seed (documented; differs
           # from the disturbance trainer's 7 and the drone-type
           # trainer's 11 so the corpora are independent draws)

FEATURE_NAMES = [
    "peak_over_threshold",   # max dip / threshold
    "log_duration",          # log10(duration_s + 1)
    "frac_above",            # fraction of dips >= threshold
    "cv",                    # std(dips) / mean(dips)
    "log_simul_links",       # log10(simul_links + 1)
    "cross_driver",          # 1 if >1 driver saw it, else 0
    "via_variance",          # 1 if the event came via variance, else 0
    "rise_fall_asymmetry",   # (# samples start->peak) / (# samples peak->end)
    "pre_std_over_threshold",  # std(first max(2, n/5) dips) / threshold
    "direction_rise",        # 1 if direction == 'rise', else 0
]

CLASSES = ["SIGNAL", "NOISE"]  # reporting order; sklearn stores
# classes_ sorted as ["NOISE", "SIGNAL"] — see the binary note above.

# ---------------------------------------------------------------- features

def extract_features(dips, threshold, duration_s, simul_links,
                     cross_driver, mesh_links, via_variance,
                     direction_rise):
    """Feature order is the §2 contract — do not reorder. The dip-
    derived features use the identical definitions as
    extractDisturbanceFeatures in lib/services/ai_classifier.dart
    (and tools/train_disturbance_clf.py); rise/fall asymmetry uses
    the identical definition as tools/train_drone_type_clf.py
    (samples start->peak INCLUSIVE of the peak sample, over samples
    peak->end INCLUSIVE of the peak sample). mesh_links is accepted
    for call-site symmetry with the other trainers but is NOT a
    noise-filter feature (the contract's 10-feature list has no
    log_mesh_links)."""
    dips = [float(d) for d in dips]
    n = len(dips)
    peak = max(dips)
    mean = sum(dips) / n
    var = sum((d - mean) ** 2 for d in dips) / n
    std = math.sqrt(var)
    ipeak = dips.index(peak)
    pre = dips[:max(2, n // 5)]
    pre_mean = sum(pre) / len(pre)
    pre_var = sum((d - pre_mean) ** 2 for d in pre) / len(pre)
    rise_n = max(1, ipeak + 1)
    fall_n = max(1, n - ipeak)
    return [
        peak / threshold,
        math.log10(duration_s + 1.0),
        sum(1.0 for d in dips if d >= threshold) / n,
        std / (mean + 1e-6),
        math.log10(simul_links + 1.0),
        1.0 if cross_driver else 0.0,
        1.0 if via_variance else 0.0,
        rise_n / fall_n,
        math.sqrt(pre_var) / threshold,
        1.0 if direction_rise else 0.0,
    ]

# ---------------------------------------------------------------- generator

def gen_noise(thr):
    """NOISE family: sine flicker / random bursts / chirp, single-
    link, short, barely above threshold. Same pattern discipline
    as train_disturbance_clf.gen_interference, with the peak cap
    lowered to 2.0 * thr and simul forced to 1."""
    dur = random.uniform(1.0, 25.0)
    n = max(8, int(dur * 4))
    peak = random.uniform(1.05, 2.0) * thr
    pattern = random.choice(["sine", "bursts", "chirp"])
    if pattern == "sine":
        f = random.uniform(0.5, 3.0)
        ph = random.uniform(0, 6.28)
        series = [peak * abs(math.sin(ph + f * i / n * 6.28))
                  * random.uniform(0.4, 1.0) for i in range(n)]
    elif pattern == "bursts":
        series = []
        on = random.random() < 0.5
        left = random.randint(1, 8)
        for _ in range(n):
            if left == 0:
                on = not on
                left = random.randint(1, 8)
            left -= 1
            series.append(peak * random.uniform(0.7, 1.0) if on
                          else peak * random.uniform(0.0, 0.25))
    else:  # chirp
        f0, f1 = random.uniform(0.3, 1.0), random.uniform(2.0, 4.0)
        ph = random.uniform(0, 6.28)
        series = []
        phase = ph
        for i in range(n):
            f = f0 + (f1 - f0) * i / n
            phase += f / n * 6.283
            series.append(peak * abs(math.sin(phase))
                          * random.uniform(0.4, 1.0))
    return _dist._noisy(series, thr, sigma=0.25), dur


def make_dataset(n_noise=6000, n_signal=6000, seed=SEED):
    """Generate the synthetic corpus.

    SIGNAL = 4500 drone-class events (1500 each of FIXED_WING,
    ONE_WAY_ATTACK, SMALL_ROTOR from train_drone_type_clf) + 750
    PASSING + 750 LINGERING (from train_disturbance_clf).
    NOISE = 6000 interference-family events (gen_noise above).
    (75% drone-class / 25% sustained — the counts follow from
    n_signal // 4 per drone class and the remainder split
    between PASSING and LINGERING; see the code below.)
    """
    random.seed(seed)
    np.random.seed(seed)
    X, y = [], []

    def add(dips, dur, simul, label):
        thr = _last_thr[0]
        cross = simul > 1 and random.random() < 0.35
        mesh = random.randint(2, 40)
        # direction / via_variance: uniform random, independent of
        # class (see the honesty note in the module docstring).
        via = random.random() < 0.5
        direction_rise = random.random() < 0.5
        X.append(extract_features(dips, thr, dur, simul, cross, mesh,
                                  via, direction_rise))
        y.append(label)

    # NOISE first so the RNG stream order is fixed and documented.
    _last_thr = [0.0]
    for _ in range(n_noise):
        thr = random.uniform(4.0, 10.0)
        _last_thr[0] = thr
        dips, dur = gen_noise(thr)
        add(dips, dur, 1, "NOISE")  # single-link, cross_driver = 0

    # SIGNAL: drone classes (1000 each).
    n_drone_each = n_signal // 4
    for label, gen in (("FIXED_WING", _dtype.gen_fixed_wing),
                       ("ONE_WAY_ATTACK", _dtype.gen_one_way_attack),
                       ("SMALL_ROTOR", _dtype.gen_small_rotor)):
        for _ in range(n_drone_each):
            thr = random.uniform(4.0, 10.0)
            _last_thr[0] = thr
            dips, dur, simul, _size = gen(thr)
            add(dips, dur, simul, "SIGNAL")
    # SIGNAL: sustained PASSING / LINGERING-style events.
    n_sust_each = (n_signal - 3 * n_drone_each) // 2
    for label, gen in (("PASSING", _dist.gen_passing),
                       ("LINGERING", _dist.gen_lingering)):
        for _ in range(n_sust_each):
            thr = random.uniform(4.0, 10.0)
            _last_thr[0] = thr
            dips, dur, simul = gen(thr)
            add(dips, dur, simul, "SIGNAL")
    return np.array(X), np.array(y)


# ---------------------------------------------------------------- main

def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None,
                    help="model output path (default: the shipped asset); "
                         "the golden file is only written with the default "
                         "output, so ablation runs never touch it")
    ap.add_argument("--n-per-class", type=int, default=6000,
                    help="synthetic events per class (default 6000)")
    args = ap.parse_args(argv)

    X, y = make_dataset(n_noise=args.n_per_class,
                        n_signal=args.n_per_class)
    Xtr, Xte, ytr, yte = train_test_split(
        X, y, test_size=0.2, random_state=SEED, stratify=y)
    print(f"corpus: {len(X)} synthetic events "
          f"({args.n_per_class} SIGNAL + {args.n_per_class} NOISE)")
    print(f"train: {len(Xtr)}  holdout: {len(Xte)} "
          f"(stratified 80/20, seed {SEED})")

    scaler = StandardScaler().fit(Xtr)
    # Hidden sizes (24, 12): same shape as the shipped disturbance
    # classifier — the TinyMlp kernel handles any relu MLP, and
    # keeping the shape means the latency/memory card is identical
    # in kind (10->24->12->1, 577 parameters, ~5 KB of weights).
    # Binary case: sklearn emits ONE logistic output modelling
    # P(classNames[1]) = P(SIGNAL); TinyMlp mirrors this exactly.
    clf = MLPClassifier(hidden_layer_sizes=(24, 12), activation="relu",
                        max_iter=800, random_state=SEED)
    clf.fit(scaler.transform(Xtr), ytr)
    acc = clf.score(scaler.transform(Xte), yte)
    print(f"holdout accuracy: {acc:.3f}  (n_test={len(Xte)})")
    print(f"sklearn classes_: {list(clf.classes_)} "
          f"(single logistic output models P({clf.classes_[1]}))")
    ypred = clf.predict(scaler.transform(Xte))
    print("per-class precision / recall (holdout):")
    print(classification_report(yte, ypred, labels=CLASSES,
                                target_names=CLASSES, digits=3))
    print("confusion matrix (rows=true, cols=pred):")
    print(f"  classes: {CLASSES}")
    print(confusion_matrix(yte, ypred, labels=CLASSES))

    # Golden vector: fixed features -> expected probabilities.
    # Deliberately a BORDERLINE event (weak peak, short, flickery,
    # single-link) rather than a textbook SIGNAL one: its
    # probabilities are non-degenerate (~0.76 / ~0.24), so the Dart
    # golden test exercises the kernel arithmetic instead of a
    # saturated logistic.
    golden_x = [1.3, 0.5, 0.4, 0.7, 0.3, 0.0, 0.0, 1.0, 0.2, 0.0]
    golden_p = clf.predict_proba(scaler.transform([golden_x]))[0]
    print("golden:", [round(float(p), 4) for p in golden_p],
          "->", clf.classes_[int(np.argmax(golden_p))])

    # NOTE: labels=CLASSES is load-bearing here. sklearn matches
    # target_names to its SORTED labels ["NOISE", "SIGNAL"]; without
    # labels=, the SIGNAL/NOISE rows in the report (and the
    # holdout_per_class JSON below) come out SWAPPED — the shipped
    # model once carried SIGNAL precision 0.955 / recall 0.988 when
    # the true values are 0.988 / 0.953 (see the confusion matrix,
    # which always passed labels=CLASSES explicitly).
    report = classification_report(yte, ypred, labels=CLASSES,
                                   target_names=CLASSES,
                                   digits=4, output_dict=True)
    model = {
        "name": "noise_filter",
        "version": 1,
        "trained_at": datetime.now(timezone.utc).isoformat(),
        "feature_names": FEATURE_NAMES,
        "classes": list(clf.classes_),
        "scaler_mean": [float(v) for v in scaler.mean_],
        "scaler_scale": [float(v) for v in scaler.scale_],
        "layers": [
            {"W": coefs.T.tolist(), "b": intercepts.tolist()}
            for coefs, intercepts in zip(clf.coefs_, clf.intercepts_)
        ],
        "activation": "relu",
        "holdout_accuracy": round(float(acc), 4),
        "holdout_per_class": {
            c: {"precision": round(float(report[c]["precision"]), 4),
                "recall": round(float(report[c]["recall"]), 4),
                "support": int(report[c]["support"])}
            for c in CLASSES
        },
        "n_train": int(len(Xtr)),
        "note": "Trained on SYNTHETIC dip-series models only "
                "(seed 13, deterministic; generator ranges in the "
                "trainer header). NOISE = sine flicker / random "
                "bursts / chirp, single-link, short, barely above "
                "threshold; SIGNAL = the three drone-type classes + "
                "sustained PASSING / LINGERING-style events. No "
                "public drone-RF dataset fits: all checked sets are "
                "raw I/Q of the drone's own link and Outride has no "
                "I/Q input; none contains Group 2-3 / Geran-Shahed. "
                "The flag is a heuristic: it withholds ML upgrade "
                "weight and is displayed, but NEVER drops an alert "
                "or lowers confidence below the RF baseline. "
                "SYNTHETIC HOLDOUT ACCURACY DOES NOT ESTABLISH FIELD "
                "ACCURACY — no real-data validation has been "
                "performed yet. ML corroborates/upgrades only; the "
                "deterministic RF tripwire stays detection authority.",
    }

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "assets", "models",
                                   "noise_filter.json")
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "w") as f:
        json.dump(model, f)
    print("wrote", out)

    if args.out:
        print("custom --out: golden file NOT written (shipped golden "
              "belongs to the shipped weights)")
    else:
        golden = {"x": golden_x,
                  "probs": [float(p) for p in golden_p],
                  "classes": list(clf.classes_)}
        gout = os.path.join(root, "test", "noise_filter_golden.json")
        os.makedirs(os.path.dirname(gout), exist_ok=True)
        with open(gout, "w") as f:
            json.dump(golden, f)
        print("wrote", gout)

    # Reproducibility note (contract §5): same seed -> same split,
    # weights, and metrics. sklearn's solver is deterministic given
    # random_state, but BLAS threading can move the last bits of
    # float arithmetic; re-running this trainer should reproduce
    # holdout accuracy to within 0.002 and golden probabilities to
    # within 1e-4. The Dart golden test itself checks to 1e-6
    # against the SHIPPED weights file, not against a re-run.

if __name__ == "__main__":
    main()
