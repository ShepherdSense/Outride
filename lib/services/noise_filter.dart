/// Embedded false-alarm / noise filter — the app's small, task-oriented AI.
///
/// A tiny trained neural network (10 features -> 24 -> 12 -> 1 logistic
/// output), NOT an LLM. It returns P(noise) for one CLOSED radio
/// disturbance event: SIGNAL = a real crossing / presence event,
/// NOISE = RF flicker / interference (sine flicker, random bursts,
/// chirp — single-link, short, barely above threshold, high CV).
///
/// EFFECT (contract §3b): a `noiseScore >= 0.50` flags the event
/// likely-noise. The flag is DISPLAYED ("LIKELY NOISE — check before
/// acting") and withholds ALL ML upgrade weight for that event (see
/// [mlDroneTypeCorroboration] in drone_type_classifier.dart). It NEVER
/// lowers displayed confidence below the RF baseline, NEVER drops the
/// alert, NEVER suppresses a voice/push notification.
///
/// Honest-scope rules, enforced by design (see docs/ml_build_contract.md):
/// - It was trained on SYNTHETIC dip-series models, so the flag is a
///   heuristic shown with the tripwire data intact, never a verdict.
/// - Inference runs on the shared [TinyMlp] kernel: pure Dart math,
///   no native plugin. test/noise_filter_golden.json checks the kernel
///   numerically against the Python trainer.
///
/// Binary-output note: sklearn sorts the class labels, so the exported
/// classes are ["NOISE", "SIGNAL"] and the single logistic output of
/// the MLP models P(SIGNAL) — the second class. P(noise) = 1 −
/// P(SIGNAL), exactly as [TinyMlp] maps it in `predictProbs`.
///
/// Feature order MUST match tools/train_noise_filter.py §2. The
/// dip-derived features use the identical definitions as
/// [extractDisturbanceFeatures] in lib/services/ai_classifier.dart;
/// rise/fall asymmetry uses the identical definition as
/// tools/train_drone_type_clf.py (samples start->peak INCLUSIVE of the
/// peak sample, over samples peak->end INCLUSIVE of the peak sample).
library;

import 'dart:math';

import 'package:flutter/services.dart';

import 'tiny_ml.dart';

/// Flag rule (contract §3b): `noiseScore >= 0.50` → likely-noise.
const double kNoiseFlagThreshold = 0.50;

/// Feature order MUST match tools/train_noise_filter.py §2.
///
/// Degenerate-input guards (the trainer never sees these; they only
/// keep a short or dirty history from crashing the app): an empty dip
/// series returns all zeros; non-finite dips are treated as 0.0; a
/// non-finite or non-positive threshold falls back to 1.0; negative
/// durations clamp to 0.
List<double> extractNoiseFeatures({
  required List<double> dips,
  required double threshold,
  required double durationSecs,
  required int simulLinks,
  required bool crossDriver,
  required bool viaVariance,
  required String direction,
}) {
  if (dips.isEmpty) return List<double>.filled(10, 0.0);
  final clean = [
    for (final d in dips) d.isFinite ? d : 0.0,
  ];
  final thr = threshold.isFinite && threshold > 0 ? threshold : 1.0;
  final dur = durationSecs.isFinite && durationSecs > 0 ? durationSecs : 0.0;
  final n = clean.length;
  var peak = clean[0];
  var ipeak = 0;
  var sum = 0.0;
  var above = 0.0;
  for (var i = 0; i < n; i++) {
    final d = clean[i];
    if (d > peak) {
      peak = d;
      ipeak = i;
    }
    sum += d;
    if (d >= thr) above += 1.0;
  }
  final mean = sum / n;
  var v = 0.0;
  for (final d in clean) {
    v += (d - mean) * (d - mean);
  }
  final std = sqrt(v / n);
  // Clamp to n: a 1-sample series would otherwise index clean[1]
  // below (unreachable in-app today — _classifyEvent needs >= 4
  // samples — but the extractor must not crash on a short series).
  var preN = max(2, n ~/ 5);
  if (preN > n) preN = n;
  var preSum = 0.0;
  for (var i = 0; i < preN; i++) {
    preSum += clean[i];
  }
  final preMean = preSum / preN;
  var preV = 0.0;
  for (var i = 0; i < preN; i++) {
    preV += (clean[i] - preMean) * (clean[i] - preMean);
  }
  final preStd = sqrt(preV / preN);
  final riseN = max(1, ipeak + 1);
  final fallN = max(1, n - ipeak);
  return [
    peak / thr,
    log(dur + 1.0) / ln10,
    above / n,
    std / (mean + 1e-6),
    log(max(0, simulLinks) + 1.0) / ln10,
    crossDriver ? 1.0 : 0.0,
    viaVariance ? 1.0 : 0.0,
    riseN / fallN,
    preStd / thr,
    direction == 'rise' ? 1.0 : 0.0,
  ];
}

class NoiseFilter {
  NoiseFilter._(this._mlp);

  final TinyMlp _mlp;

  static NoiseFilter? _instance;

  /// Loads the bundled model once; null when the asset is missing.
  static Future<NoiseFilter?> load() async {
    if (_instance != null) return _instance;
    try {
      final raw =
          await rootBundle.loadString('assets/models/noise_filter.json');
      _instance = NoiseFilter.fromJson(TinyMlp.decodeJson(raw));
      return _instance;
    } catch (_) {
      return null;
    }
  }

  /// Build from a decoded model document (the format written by
  /// tools/train_noise_filter.py). Public for tests.
  factory NoiseFilter.fromJson(Map<String, dynamic> j) =>
      NoiseFilter._(TinyMlp.fromJson(j));

  Map<String, double> predictProbs(List<double> features) =>
      _mlp.predictProbs(features);

  /// P(noise) for the feature vector. sklearn sorts the classes to
  /// ["NOISE", "SIGNAL"], so the single logistic output models
  /// P(SIGNAL) and P(noise) = 1 − P(SIGNAL) — exactly the mapping
  /// [TinyMlp.predictProbs] applies.
  ///
  /// Returns [double.nan] (never 0.0) when neither probability is
  /// usable: 0.0 would read as "definitely not noise" for garbage
  /// input. The caller ([AppState._classifyEvent]) drops non-finite
  /// scores via its `isFinite` guard, so a NaN attaches no score.
  double noiseScore(List<double> features) {
    final probs = _mlp.predictProbs(features);
    final pNoise = probs['NOISE'];
    if (pNoise != null && pNoise.isFinite) return pNoise;
    final pSignal = probs['SIGNAL'];
    if (pSignal != null && pSignal.isFinite) return 1.0 - pSignal;
    return double.nan;
  }

  double get holdoutAccuracy => _mlp.holdoutAccuracy;
}
