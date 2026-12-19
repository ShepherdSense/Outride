/// Embedded drone-type classifier — the app's small, task-oriented AI.
///
/// A tiny trained neural network (14 features -> 24 -> 12 -> 4 classes),
/// NOT an LLM. It classifies one CLOSED radio disturbance event as one of
/// four SIZE/SPEED/SHAPE classes (never an identification of a specific
/// airframe): FIXED_WING / ONE_WAY_ATTACK / SMALL_ROTOR / UNKNOWN.
///
/// Honest-scope rules, enforced by design (see docs/ml_build_contract.md):
/// - Detection stays DETERMINISTIC (the tripwire). This model only
///   classifies what the tripwire already found — it can never suppress
///   an alert, and its labels are estimates shown with confidence and
///   the EST marker, never identifications.
/// - It was trained on SYNTHETIC dip-series models, so the UI always
///   shows "(synthetic-trained)" beside the guess.
/// - The poll cadence is seconds, so rotor-blade modulation is NOT
///   observable: `local_peaks` counts ENVELOPE-level humps (seconds
///   apart), not rotor cycles.
/// - Confidence gate: a top probability below 0.55 is forced to UNKNOWN
///   (contract §3a) — never force a confident label.
/// - Inference runs on the shared [TinyMlp] kernel: pure Dart math,
///   no native plugin. test/drone_type_golden.json checks the kernel
///   numerically against the Python trainer.
///
/// Feature order MUST match tools/train_drone_type_clf.py. The first 10
/// features use the identical definitions as [extractDisturbanceFeatures]
/// in lib/services/ai_classifier.dart.
library;

import 'dart:math';

import 'package:flutter/services.dart';

import '../models/link_sample.dart';
import 'confidence_merger.dart';
import 'tiny_ml.dart';

/// Below this top probability the output is forced to UNKNOWN
/// (contract §3a).
const double kDroneTypeUnknownGate = 0.55;

/// Confidence at/above which a type guess may corroborate a track in
/// the merger (contract §4). Below it the guess is displayed only.
const double kDroneTypeMergerFloor = 0.60;

/// Maximum merger boost a type guess can contribute (contract §4).
const double kDroneTypeMergerBoost = 0.10;

/// Count envelope-level local maxima >= 0.6 * peak.
///
/// A local maximum at index i must STRICTLY exceed its left neighbour
/// (or be index 0) and be >= its right neighbour (or be the last
/// index). The count is capped at 5 and divided by 5, so the feature
/// is a NEAR-PEAK DWELL proxy: a long stretch spent near the peak
/// scores high, a single narrow spike scores 0.2. The strict-left
/// rule was once described as keeping a broad flat-top ONE_WAY_ATTACK
/// peak counting once, but the generator's flat top is jitter, not a
/// plateau — measured, ONE_WAY_ATTACK averages 0.993 and saturates at
/// 1.0 in ~97% of events (every jitter wiggle on the flat top is a
/// local maximum). The model learned the real distribution
/// (ONE_WAY_ATTACK recall 0.998), so the definition stays exactly
/// as-is; only this description was wrong. Mirrors
/// `_count_local_peaks` in tools/train_drone_type_clf.py exactly.
int countLocalPeaks(List<double> dips, double peak) {
  final thr = 0.6 * peak;
  var count = 0;
  final n = dips.length;
  for (var i = 0; i < n; i++) {
    final d = dips[i];
    if (d < thr) continue;
    if (i > 0 && d <= dips[i - 1]) continue;
    if (i < n - 1 && d < dips[i + 1]) continue;
    count++;
  }
  return count;
}

/// Feature order MUST match tools/train_drone_type_clf.py §2.
///
/// Degenerate-input guards (the trainer never sees these; they only
/// keep a short or dirty history from crashing the app): an empty dip
/// series returns all zeros; non-finite dips are treated as 0.0; a
/// non-finite or non-positive threshold falls back to 1.0; negative
/// durations clamp to 0.
List<double> extractDroneTypeFeatures({
  required List<double> dips,
  required double threshold,
  required double durationSecs,
  required int simulLinks,
  required bool crossDriver,
  required int meshLinks,
  required String sizeEstimate,
}) {
  if (dips.isEmpty) return List<double>.filled(14, 0.0);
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
  // Rise/fall asymmetry: samples start->peak INCLUSIVE of the peak
  // sample, over samples peak->end INCLUSIVE of the peak sample;
  // each count is >= 1 by construction.
  final riseN = max(1, ipeak + 1);
  final fallN = max(1, n - ipeak);
  final sizeNumeric = switch (sizeEstimate) {
    'S' => 0.0,
    'L' => 1.0,
    _ => 0.5,
  };
  return [
    peak / thr,
    log(dur + 1.0) / ln10,
    ipeak / max(n - 1, 1),
    std / (mean + 1e-6),
    log(max(0, simulLinks) + 1.0) / ln10,
    crossDriver ? 1.0 : 0.0,
    above / n,
    (peak - clean[n - 1]) / (peak + 1e-6),
    preStd / thr,
    log(max(0, meshLinks) + 1.0) / ln10,
    riseN / fallN,
    clean.where((d) => d >= 0.5 * peak).length / n,
    min(countLocalPeaks(clean, peak), 5) / 5.0,
    sizeNumeric,
  ];
}

/// UI display phrase for a drone-type class (contract §3a). Never the
/// raw class name alone.
String droneTypeDisplayLabel(String droneType) => switch (droneType) {
      'FIXED_WING' => 'Fixed-wing class (ScanEagle/Shadow/V-BAT-like)',
      'ONE_WAY_ATTACK' => 'One-way attack class (Geran/Shahed-like)',
      'SMALL_ROTOR' => 'Small rotor class (quad/FPV-like)',
      _ => 'Type unknown',
    };

/// Full UI line for a type guess: display phrase + confidence + EST +
/// the synthetic-trained marker, e.g.
/// "Fixed-wing class (ScanEagle/Shadow/V-BAT-like) — 62% EST
/// (synthetic-trained)".
String formatDroneTypeGuess(String droneType, double confidence) =>
    '${droneTypeDisplayLabel(droneType)} — '
    '${(confidence * 100).toStringAsFixed(0)}% EST (synthetic-trained)';

class DroneTypeClassifier {
  DroneTypeClassifier._(this._mlp);

  final TinyMlp _mlp;

  static DroneTypeClassifier? _instance;

  /// Loads the bundled model once; null when the asset is missing.
  static Future<DroneTypeClassifier?> load() async {
    if (_instance != null) return _instance;
    try {
      final raw =
          await rootBundle.loadString('assets/models/drone_type_clf.json');
      _instance =
          DroneTypeClassifier.fromJson(TinyMlp.decodeJson(raw));
      return _instance;
    } catch (_) {
      return null;
    }
  }

  /// Build from a decoded model document (the format written by
  /// tools/train_drone_type_clf.py). Public for tests.
  factory DroneTypeClassifier.fromJson(Map<String, dynamic> j) =>
      DroneTypeClassifier._(TinyMlp.fromJson(j));

  Map<String, double> predictProbs(List<double> features) =>
      _mlp.predictProbs(features);

  /// (top label, confidence), with the §3a gate applied: a top
  /// probability below 0.55 is forced to UNKNOWN regardless of the
  /// argmax. The returned confidence is the top probability itself.
  (String, double) classify(List<double> features) {
    final (label, conf) = _mlp.classify(features);
    if (conf < kDroneTypeUnknownGate) return ('UNKNOWN', conf);
    return (label, conf);
  }

  double get holdoutAccuracy => _mlp.holdoutAccuracy;
}

/// The merger contribution for one event's ML type guess (contract §4),
/// or null when the guess must not upgrade anything.
///
/// - Class UNKNOWN or confidence below 0.60: no contribution (the guess
///   is displayed only).
/// - Otherwise: boost 0.10 with gateWeight (conf − 0.60) / 0.40 clamped
///   to 0..1 — so a 60% guess counts for nothing and a 100% guess
///   counts in full. The saturating merger then caps the realised
///   upgrade below the 0.10 boost.
/// - When the event is flagged likely-noise, the contribution is still
///   returned but with gateWeight exactly 0: the upgrade is withheld
///   while the event (and its tripwire data) stays visible. The merger
///   only counts contributions with w > 0, so a zero-weight entry
///   changes nothing.
GatedCorroboration? mlDroneTypeCorroboration(CrossingEvent e) {
  final type = e.droneType;
  final conf = e.droneTypeConfidence;
  if (type == null || conf == null) return null;
  if (type == 'UNKNOWN') return null;
  if (!conf.isFinite || conf < kDroneTypeMergerFloor) return null;
  final gateWeight = e.likelyNoise
      ? 0.0
      : ((conf - kDroneTypeMergerFloor) / 0.40).clamp(0.0, 1.0);
  return GatedCorroboration(
    sensorId: 'ml_drone_type',
    boost: kDroneTypeMergerBoost,
    gateWeight: gateWeight,
    note: 'ML type guess: $type ${(conf * 100).toStringAsFixed(0)}%',
  );
}
