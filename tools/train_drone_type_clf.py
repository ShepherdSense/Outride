#!/usr/bin/env python3
"""Train Outride's embedded drone-type classifier.

A SMALL, task-oriented neural network — not an LLM. It takes 14 numeric
features describing one closed radio disturbance event and classifies it
as one of four SIZE/SPEED/SHAPE classes (never an identification of a
specific airframe):

    FIXED_WING     Group 2-3 ISR fixed-wing class (ScanEagle / Shadow /
                   V-BAT-like): fast crossing, deep dip, smooth single
                   peak, multi-link.
    ONE_WAY_ATTACK Geran / Shahed-type one-way attack class: longer
                   steady crossing, deep dip, broad flat-top peak.
    SMALL_ROTOR    small quad / FPV-class: short, moderate dip,
                   multi-peak envelope, 1-3 links, jittery.
    UNKNOWN        ambiguous: weak peak just above threshold, very
                   short, or single-link flicker.

Training data is SYNTHETIC: generated from parameterized dip-series
models, so labels are heuristics — the app shows them as estimates with
confidence and the EST marker, never as identifications, and a top
probability below 0.55 is forced to UNKNOWN (Dart-side gate).
Synthetic holdout accuracy does NOT establish field accuracy; no
real-data validation loop exists yet (see docs/tinyml_boundary.md and
docs/outride_ml_scope.md).

WHY SYNTHETIC — NO PUBLIC DATASET FITS (researcher evidence,
2026-12-09): every public drone-RF dataset checked is raw I/Q (or
spectrograms) of the drone's OWN control/video link — DroneRF
(CC BY 4.0, 3 consumer drones, lab, ~43 GB), DroneDetect (license
unverified, ~66 GB I/Q), Noisy Drone RF (Kaggle, license unverified),
RFUAV (~1.3 TB), CageDroneRF (gated, CC BY-NC-SA), DRFF-R2
(DOI 404, in press). Outride has no I/Q input — only per-link dip
time series — and none of these sets contains the threat focus
(Group 2-3 / Geran-Shahed). No public dataset was downloaded for
this build. Public sets are listed in docs/outride_ml_scope.md as
future OFFLINE-BENCHMARK options only, never as training data.

NO ROTOR-FREQUENCY CLAIM: the poll cadence is seconds, so blade /
rotor-frequency modulation is NOT observable in the dip series and
no feature here claims it. `local_peaks` counts ENVELOPE-level
humps (seconds apart), not rotor cycles.

The feature function below is mirrored EXACTLY in
lib/services/drone_type_classifier.dart (Flutter builder). A golden
test vector is exported to test/drone_type_golden.json so the Dart
inference kernel is verified numerically against this script.

Output: assets/models/drone_type_clf.json (weights + scaler + metadata)
Requires: scikit-learn, numpy  (see ~/workspace/.mlvenv)

------------------------------------------------------------------------
GENERATOR PARAMETER RANGES (per class; all seeded, deterministic)

Shared: threshold thr ~ U(4, 10) (same range as
train_disturbance_clf.py); sample rate 4 Hz (n = dur * 4 samples);
mesh links ~ U[2, 40]; cross_driver = (simul > 1 and U < 0.35);
additive Gaussian noise sigma = 0.15 * thr unless noted.

FIXED_WING — fast crossing, deep dip, smooth single peak, multi-link:
  duration  U(1.0, 4.0) s (speed x shadow-path, fast crossing)
  peak      U(2.5, 5.0) * thr (deep dip)
  shape     single Gaussian, peak position U(0.2, 0.8) of window,
            width U(0.15, 0.35) * n, rise/fall asymmetry U(0.6, 1.6)
  simul     U{2, 6} links (multi-link)
  size      L 80% / M 20% (large airframe)
  wobble    none (steady flight); noise sigma 0.15 * thr

ONE_WAY_ATTACK — longer steady crossing, deep dip, broad flat top:
  duration  U(4.0, 15.0) s
  peak      U(2.0, 4.5) * thr (deep dip)
  shape     rise -> FLAT TOP at peak +/- 10% -> fall; rise fraction
            U(0.1, 0.3), fall fraction U(0.1, 0.3) of window
  simul     U{2, 5} links
  size      L 85% / M 15%
  wobble    none; noise sigma 0.15 * thr

SMALL_ROTOR — short, moderate dip, multi-peak envelope, jittery:
  duration  U(1.5, 6.0) s
  peak      U(1.3, 2.5) * thr (moderate dip)
  shape     envelope of 2-4 Gaussian humps (each width
            U(0.08, 0.2) * n, heights U(0.6, 1.0) * peak),
            peak position of the tallest hump U(0.2, 0.8)
  jitter    additive noise sigma 0.25 * thr (jittery), plus
            0-2 single-sample dropouts to 0-30% (body-shadow
            analogue, same discipline as train_disturbance_clf.py)
  simul     U{1, 3} links
  size      S 80% / M 20%

UNKNOWN — ambiguous: three sub-families, mixed 1/3 each:
  (a) weak-short single peak: peak U(1.05, 1.4) * thr,
      duration U(0.5, 2.0) s, single Gaussian
  (b) single-link flicker: random-burst telegraph (on/off blocks
      of 1-8 samples), peak U(1.05, 1.6) * thr,
      duration U(1.0, 5.0) s
  (c) very short spike: peak U(1.1, 2.0) * thr, duration
      U(0.5, 1.2) s, narrow Gaussian (width 0.1 * n)
  simul     1 link (85%) / 2 links (15%)
  size      uniform S / M / L (no size signal — that is the point)

Everything stays SEEDED and deterministic: SEED = 11 drives the
global `random` / `numpy` streams, so re-running this script
reproduces the shipped corpus, split, and weights (modulo
sklearn/BLAS threading noise — see the reproducibility note in
main()).
"""
import json
import math
import os
import random
from datetime import datetime, timezone

import numpy as np
from sklearn.metrics import classification_report, confusion_matrix
from sklearn.model_selection import train_test_split
from sklearn.neural_network import MLPClassifier
from sklearn.preprocessing import StandardScaler

SEED = 11  # deterministic corpus/split seed (documented; differs
           # from the disturbance trainer's 7 so the corpora are
           # independent draws)

FEATURE_NAMES = [
    "peak_over_threshold",   # max dip / threshold
    "log_duration",          # log10(duration_s + 1)
    "peak_position",         # index of peak / (n-1)
    "cv",                    # std(dips) / mean(dips)
    "log_simul_links",       # log10(simul_links + 1)
    "cross_driver",          # 1 if >1 driver saw it, else 0
    "frac_above",            # fraction of dips >= threshold
    "falloff",               # (peak - last dip) / peak
    "pre_std_over_threshold",  # std(first max(2, n/5) dips) / threshold
    "log_mesh_links",        # log10(mesh_links + 1)
    "rise_fall_asymmetry",   # (# samples start->peak) / (# samples peak->end)
    "peak_width_half",       # (# samples >= 0.5 * peak) / n
    "local_peaks",           # min(# local maxima >= 0.6 * peak, 5) / 5
    "size_numeric",          # S -> 0.0, M -> 0.5, L -> 1.0
]

CLASSES = ["FIXED_WING", "ONE_WAY_ATTACK", "SMALL_ROTOR", "UNKNOWN"]

# ---------------------------------------------------------------- features

def _count_local_peaks(dips, peak):
    """Count envelope-level local maxima >= 0.6 * peak.

    A local maximum at index i requires dips[i] to STRICTLY exceed
    its left neighbour (or be index 0) and to be >= its right
    neighbour (or be the last index). The count is capped at 5 and
    divided by 5, so the feature is a NEAR-PEAK DWELL proxy: a long
    stretch spent near the peak scores high, a single narrow spike
    scores 0.2.

    What it does NOT do: the strict-left rule was once described as
    keeping a broad flat-top ONE_WAY_ATTACK peak counting once, but
    the generator's flat top is jitter, not a plateau — measured on
    2,000 ONE_WAY_ATTACK events the feature averages 0.993 and
    saturates at 1.0 in ~97% of them (every jitter wiggle on the flat
    top is a local maximum). The model learned the REAL distribution
    (ONE_WAY_ATTACK recall 0.998), so the feature definition stays
    exactly as-is; only this description was wrong. Mirrored
    exactly in lib/services/drone_type_classifier.dart.
    """
    thr = 0.6 * peak
    count = 0
    n = len(dips)
    for i, d in enumerate(dips):
        if d < thr:
            continue
        if i > 0 and d <= dips[i - 1]:
            continue
        if i < n - 1 and d < dips[i + 1]:
            continue
        count += 1
    return count


def extract_features(dips, threshold, duration_s, simul_links,
                     cross_driver, mesh_links, size_numeric):
    """Feature order is the §2 contract — do not reorder. The first
    10 features use the identical definitions as
    extractDisturbanceFeatures in lib/services/ai_classifier.dart
    (and tools/train_disturbance_clf.py)."""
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
    # rise/fall asymmetry: samples start->peak INCLUSIVE of the peak
    # sample, over samples peak->end INCLUSIVE of the peak sample;
    # each count is >= 1 by construction.
    rise_n = max(1, ipeak + 1)
    fall_n = max(1, n - ipeak)
    return [
        peak / threshold,
        math.log10(duration_s + 1.0),
        ipeak / max(n - 1, 1),
        std / (mean + 1e-6),
        math.log10(simul_links + 1.0),
        1.0 if cross_driver else 0.0,
        sum(1.0 for d in dips if d >= threshold) / n,
        (peak - dips[-1]) / (peak + 1e-6),
        math.sqrt(pre_var) / threshold,
        math.log10(mesh_links + 1.0),
        rise_n / fall_n,
        sum(1.0 for d in dips if d >= 0.5 * peak) / n,
        min(_count_local_peaks(dips, peak), 5) / 5.0,
        float(size_numeric),
    ]

# ---------------------------------------------------------------- generator

def _noisy(series, thr, sigma=0.15):
    return [max(0.0, d + random.gauss(0, sigma * thr)) for d in series]


def _size_for(cls):
    r = random.random()
    if cls == "FIXED_WING":
        return 1.0 if r < 0.80 else 0.5
    if cls == "ONE_WAY_ATTACK":
        return 1.0 if r < 0.85 else 0.5
    if cls == "SMALL_ROTOR":
        return 0.0 if r < 0.80 else 0.5
    return random.choice([0.0, 0.5, 1.0])  # UNKNOWN: no size signal


def _mesh_and_cross(simul):
    mesh = random.randint(2, 40)
    cross = simul > 1 and random.random() < 0.35
    return cross, mesh


def gen_fixed_wing(thr):
    dur = random.uniform(1.0, 4.0)
    n = max(4, int(dur * 4))
    peak = random.uniform(2.5, 5.0) * thr
    t0 = random.uniform(0.2, 0.8) * n
    w = random.uniform(0.15, 0.35) * n
    asym = random.uniform(0.6, 1.6)
    series = []
    for i in range(n):
        ww = w if i <= t0 else w * asym
        series.append(peak * math.exp(-((i - t0) / ww) ** 2))
    simul = random.randint(2, 6)
    return _noisy(series, thr), dur, simul, _size_for("FIXED_WING")


def gen_one_way_attack(thr):
    dur = random.uniform(4.0, 15.0)
    n = max(8, int(dur * 4))
    peak = random.uniform(2.0, 4.5) * thr
    rise_frac = random.uniform(0.1, 0.3)
    fall_frac = random.uniform(0.1, 0.3)
    rise_n = max(1, int(n * rise_frac))
    fall_n = max(1, int(n * fall_frac))
    series = []
    for i in range(n):
        if i < rise_n:
            level = peak * (i + 1) / rise_n
        elif i >= n - fall_n:
            level = peak * (n - i) / fall_n
        else:
            level = peak * random.uniform(0.9, 1.0)
        series.append(level)
    simul = random.randint(2, 5)
    return _noisy(series, thr), dur, simul, _size_for("ONE_WAY_ATTACK")


def gen_small_rotor(thr):
    dur = random.uniform(1.5, 6.0)
    n = max(6, int(dur * 4))
    peak = random.uniform(1.3, 2.5) * thr
    n_humps = random.randint(2, 4)
    humps = []
    for _ in range(n_humps):
        humps.append((random.uniform(0.1, 0.9) * n,
                      random.uniform(0.08, 0.2) * n,
                      random.uniform(0.6, 1.0) * peak))
    series = []
    for i in range(n):
        v = 0.0
        for c, w, h in humps:
            v += h * math.exp(-((i - c) / w) ** 2)
        series.append(min(peak * 1.15, v))
    # Jittery: heavier noise + 0-2 single-sample dropouts
    # (body-shadow analogue, same discipline as the disturbance
    # trainer's _body_shadow_dropouts).
    series = _noisy(series, thr, sigma=0.25)
    for _ in range(random.randint(0, 2)):
        j = random.randint(0, n - 1)
        series[j] *= random.uniform(0.0, 0.3)
    simul = random.randint(1, 3)
    return series, dur, simul, _size_for("SMALL_ROTOR")


def gen_unknown(thr):
    family = random.choice(["weak", "flicker", "spike"])
    if family == "weak":
        dur = random.uniform(0.5, 2.0)
        n = max(4, int(dur * 4))
        peak = random.uniform(1.05, 1.4) * thr
        t0 = random.uniform(0.2, 0.8) * n
        w = random.uniform(0.15, 0.35) * n
        series = [peak * math.exp(-((i - t0) / w) ** 2)
                  for i in range(n)]
        series = _noisy(series, thr)
    elif family == "flicker":
        dur = random.uniform(1.0, 5.0)
        n = max(4, int(dur * 4))
        peak = random.uniform(1.05, 1.6) * thr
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
        series = _noisy(series, thr, sigma=0.25)
    else:  # spike
        dur = random.uniform(0.5, 1.2)
        n = max(4, int(dur * 4))
        peak = random.uniform(1.1, 2.0) * thr
        t0 = random.uniform(0.3, 0.7) * n
        w = 0.1 * n
        series = [peak * math.exp(-((i - t0) / w) ** 2)
                  for i in range(n)]
        series = _noisy(series, thr)
    simul = 1 if random.random() < 0.85 else 2
    return series, dur, simul, _size_for("UNKNOWN")


GENERATORS = {
    "FIXED_WING": gen_fixed_wing,
    "ONE_WAY_ATTACK": gen_one_way_attack,
    "SMALL_ROTOR": gen_small_rotor,
    "UNKNOWN": gen_unknown,
}


def make_dataset(n_per_class=4000, seed=SEED):
    """Generate the synthetic corpus (n_per_class per class)."""
    random.seed(seed)
    np.random.seed(seed)
    X, y = [], []
    for label, gen in GENERATORS.items():
        for _ in range(n_per_class):
            thr = random.uniform(4.0, 10.0)
            dips, dur, simul, size = gen(thr)
            cross, mesh = _mesh_and_cross(simul)
            X.append(extract_features(dips, thr, dur, simul, cross,
                                      mesh, size))
            y.append(label)
    return np.array(X), np.array(y)


# ---------------------------------------------------------------- main

def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=None,
                    help="model output path (default: the shipped asset); "
                         "the golden file is only written with the default "
                         "output, so ablation runs never touch it")
    ap.add_argument("--n-per-class", type=int, default=4000,
                    help="synthetic events per class (default 4000)")
    args = ap.parse_args(argv)

    X, y = make_dataset(n_per_class=args.n_per_class)
    Xtr, Xte, ytr, yte = train_test_split(
        X, y, test_size=0.2, random_state=SEED, stratify=y)
    print(f"corpus: {len(X)} synthetic events "
          f"({args.n_per_class} per class x {len(CLASSES)} classes)")
    print(f"train: {len(Xtr)}  holdout: {len(Xte)} "
          f"(stratified 80/20, seed {SEED})")

    scaler = StandardScaler().fit(Xtr)
    # Hidden sizes (24, 12): same shape as the shipped disturbance
    # classifier — the TinyMlp kernel handles any relu MLP, and
    # keeping the shape means the latency/memory card is identical
    # in kind (14->24->12->4, 712 parameters, ~6 KB of weights).
    clf = MLPClassifier(hidden_layer_sizes=(24, 12), activation="relu",
                        max_iter=800, random_state=SEED)
    clf.fit(scaler.transform(Xtr), ytr)
    acc = clf.score(scaler.transform(Xte), yte)
    print(f"holdout accuracy: {acc:.3f}  (n_test={len(Xte)})")
    ypred = clf.predict(scaler.transform(Xte))
    print("per-class precision / recall (holdout):")
    print(classification_report(yte, ypred, labels=CLASSES,
                                target_names=CLASSES, digits=3))
    print("confusion matrix (rows=true, cols=pred):")
    print(f"  classes: {CLASSES}")
    print(confusion_matrix(yte, ypred, labels=CLASSES))

    # Golden vector: fixed features -> expected probabilities.
    # Deliberately an AMBIGUOUS event (weak peak, short, single-link,
    # jittery, small size) rather than a textbook FIXED_WING one:
    # its probabilities are non-degenerate (top ~0.89, second ~0.11),
    # so the Dart golden test exercises the kernel arithmetic instead
    # of a saturated softmax.
    golden_x = [1.3, 0.3, 0.5, 0.6, 0.3, 0.0, 0.4, 0.5, 0.2, 0.3,
                1.0, 0.2, 0.4, 0.0]
    golden_p = clf.predict_proba(scaler.transform([golden_x]))[0]
    print("golden:", [round(float(p), 4) for p in golden_p],
          "->", clf.classes_[int(np.argmax(golden_p))])

    # labels=CLASSES is explicit here on purpose: sklearn matches
    # target_names to its SORTED labels, and these CLASSES happen to
    # already be alphabetical, so the mapping is correct either way —
    # but passing labels= pins it, so a future class reorder cannot
    # silently swap the rows (the trap that once shipped swapped
    # SIGNAL/NOISE numbers in the noise filter's model JSON).
    report = classification_report(yte, ypred, labels=CLASSES,
                                   target_names=CLASSES,
                                   digits=4, output_dict=True)
    model = {
        "name": "drone_type_clf",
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
                "(seed 11, deterministic; generator ranges in the "
                "trainer header). No public drone-RF dataset fits: "
                "all checked sets are raw I/Q of the drone's own "
                "link and Outride has no I/Q input; none contains "
                "Group 2-3 / Geran-Shahed. Labels are size/speed/"
                "shape CLASS heuristics shown as estimates with "
                "confidence (EST, synthetic-trained), never "
                "identifications of a specific airframe. SYNTHETIC "
                "HOLDOUT ACCURACY DOES NOT ESTABLISH FIELD "
                "ACCURACY — no real-data validation has been "
                "performed yet. ML corroborates/upgrades only; the "
                "deterministic RF tripwire stays detection authority.",
    }

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = args.out or os.path.join(root, "assets", "models",
                                   "drone_type_clf.json")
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
        gout = os.path.join(root, "test", "drone_type_golden.json")
        os.makedirs(os.path.dirname(gout), exist_ok=True)
        with open(gout, "w") as f:
            json.dump(golden, f)
        print("wrote", gout)

    # Reproducibility note (contract §5): same seed -> same split,
    # weights, and metrics. sklearn's LBFGS/Adam solver is
    # deterministic given random_state, but BLAS threading can move
    # the last bits of float arithmetic; re-running this trainer
    # should reproduce holdout accuracy to within 0.002 and golden
    # probabilities to within 1e-4. The Dart golden test itself
    # checks to 1e-6 against the SHIPPED weights file, not against
    # a re-run.

if __name__ == "__main__":
    main()
