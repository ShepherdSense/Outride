/// Tests for the drone-type classifier (contract §2/§3a/§7).
///
/// Extractor expectations are the exact outputs of
/// tools/train_drone_type_clf.py `extract_features` on the same fixed
/// dip series (verified against the trainer, not hand-computed), so a
/// Dart/Python mirror drift fails here first. The golden test loads
/// the SHIPPED model JSON through the real TinyMlp kernel and checks
/// its probabilities against test/drone_type_golden.json to 1e-6,
/// mirroring test/ai_golden_test.dart.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/link_sample.dart';
import 'package:outride/services/drone_type_classifier.dart';
import 'package:outride/services/tiny_ml.dart';

void _expectFeatures(List<double> got, List<double> want) {
  expect(got, hasLength(want.length));
  for (var i = 0; i < want.length; i++) {
    expect(got[i], closeTo(want[i], 1e-9), reason: 'feature $i');
  }
}

void main() {
  group('extractDroneTypeFeatures mirrors the trainer', () {
    test('fixed dip series matches train_drone_type_clf.py exactly', () {
      _expectFeatures(
        extractDroneTypeFeatures(
          dips: [1, 2, 5, 9, 12, 10, 6, 3, 2, 1],
          threshold: 6.0,
          durationSecs: 4.0,
          simulLinks: 3,
          crossDriver: true,
          meshLinks: 12,
          sizeEstimate: 'M',
        ),
        [
          2.0,
          0.698970004336,
          0.444444444444,
          0.746386767794,
          0.602059991328,
          1.0,
          0.4,
          0.916666590278,
          0.083333333333,
          1.113943352307,
          0.833333333333,
          0.4,
          0.2,
          0.5,
        ],
      );
    });

    test('flat-top plateau counts as ONE local peak (strict-left rule)',
        () {
      // [2, 8, 8, 8, 3]: the three 8s form one plateau. A per-sample
      // count would report 3 peaks (0.6); the strict-left rule reports
      // 1 (0.2) — so a broad flat-top ONE_WAY_ATTACK peak does not
      // masquerade as a multi-peak SMALL_ROTOR envelope.
      final f = extractDroneTypeFeatures(
        dips: [2, 8, 8, 8, 3],
        threshold: 4.0,
        durationSecs: 2.0,
        simulLinks: 1,
        crossDriver: false,
        meshLinks: 5,
        sizeEstimate: 'L',
      );
      expect(f[12], closeTo(0.2, 1e-9));
      _expectFeatures(f, [
        2.0,
        0.47712125472,
        0.25,
        0.467746814742,
        0.301029995664,
        0.0,
        0.6,
        0.624999921875,
        0.75,
        0.778151250384,
        0.5,
        0.6,
        0.2,
        1.0,
      ]);
    });

    test('three-envelope-hump series counts three local peaks', () {
      expect(countLocalPeaks([1, 6, 2, 7, 1, 6, 1], 7), 3);
      final f = extractDroneTypeFeatures(
        dips: [1, 6, 2, 7, 1, 6, 1],
        threshold: 4.0,
        durationSecs: 3.0,
        simulLinks: 2,
        crossDriver: false,
        meshLinks: 8,
        sizeEstimate: 'S',
      );
      expect(f[12], closeTo(0.6, 1e-9));
      _expectFeatures(f, [
        1.75,
        0.602059991328,
        0.5,
        0.745355775104,
        0.47712125472,
        0.0,
        0.428571428571,
        0.857142734694,
        0.625,
        0.954242509439,
        1.0,
        0.428571428571,
        0.6,
        0.0,
      ]);
    });

    test('rise/fall asymmetry counts the peak sample on BOTH sides', () {
      // Peak at index 1 of 3: rise = 2 samples (0, 1), fall = 2
      // samples (1, 2) — inclusive on both sides, so asymmetry is
      // 1.0. The inclusive-count proof is the NaN-guard case below,
      // where the peak sits at the last index: rise = 3, fall = 1.
      final f = extractDroneTypeFeatures(
        dips: [1.0, 5.0, 2.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        meshLinks: 2,
        sizeEstimate: 'S',
      );
      expect(f[10], closeTo(1.0, 1e-9));
      _expectFeatures(f, [
        1.25,
        0.301029995664,
        0.5,
        0.637377200183,
        0.301029995664,
        0.0,
        0.333333333333,
        0.59999988,
        0.5,
        0.47712125472,
        1.0,
        0.333333333333,
        0.2,
        0.0,
      ]);
    });

    test('size mapping: S 0.0, M 0.5, L 1.0, unknown 0.5', () {
      List<double> feats(String size) => extractDroneTypeFeatures(
            dips: [1.0, 5.0, 2.0],
            threshold: 4.0,
            durationSecs: 1.0,
            simulLinks: 1,
            crossDriver: false,
            meshLinks: 2,
            sizeEstimate: size,
          );
      expect(feats('S')[13], 0.0);
      expect(feats('M')[13], 0.5);
      expect(feats('L')[13], 1.0);
      expect(feats('?')[13], 0.5);
    });

    test('edge cases: empty history is zeros, short series works', () {
      expect(
        extractDroneTypeFeatures(
          dips: [],
          threshold: 6.0,
          durationSecs: 1.0,
          simulLinks: 1,
          crossDriver: false,
          meshLinks: 2,
          sizeEstimate: 'M',
        ),
        List<double>.filled(14, 0.0),
      );
      // n = 3 (< 4) still extracts — the <4 guard lives at the
      // _classifyEvent call site, not in the extractor.
      final f = extractDroneTypeFeatures(
        dips: [1.0, 5.0, 2.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        meshLinks: 2,
        sizeEstimate: 'S',
      );
      expect(f, hasLength(14));
      expect(f.every((v) => v.isFinite), isTrue);
      // n = 1: preN (max(2, n~/5)) is clamped to n, so the pre-window
      // loop never indexes clean[1].
      final one = extractDroneTypeFeatures(
        dips: [5.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        meshLinks: 2,
        sizeEstimate: 'S',
      );
      expect(one, hasLength(14));
      expect(one.every((v) => v.isFinite), isTrue);
    });

    test('NaN guards: a NaN dip is treated as 0.0, never propagates',
        () {
      final f = extractDroneTypeFeatures(
        dips: [1.0, double.nan, 5.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        meshLinks: 2,
        sizeEstimate: 'M',
      );
      expect(f.every((v) => v.isFinite), isTrue);
      _expectFeatures(f, [
        1.25,
        0.301029995664,
        1.0,
        1.080122909673,
        0.301029995664,
        0.0,
        0.333333333333,
        0.0,
        0.125,
        0.47712125472,
        3.0,
        0.333333333333,
        0.2,
        0.5,
      ]);
    });
  });

  group('DroneTypeClassifier wrapper', () {
    test('shipped weights reproduce the golden vector to 1e-6', () {
      final modelJson = jsonDecode(
        File('assets/models/drone_type_clf.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final golden = jsonDecode(
        File('test/drone_type_golden.json').readAsStringSync(),
      ) as Map<String, dynamic>;

      final mlp = TinyMlp.fromJson(modelJson);
      final x =
          (golden['x'] as List).map((v) => (v as num).toDouble()).toList();
      final classes = (golden['classes'] as List).map((c) => '$c').toList();
      final expected =
          (golden['probs'] as List).map((v) => (v as num).toDouble()).toList();

      expect(mlp.classNames, classes);
      final probs = mlp.predictProbs(x);
      for (var i = 0; i < classes.length; i++) {
        expect(
          probs[classes[i]],
          closeTo(expected[i], 1e-6),
          reason: 'golden probability drift for class ${classes[i]}',
        );
      }
      final (label, confidence) = mlp.classify(x);
      var best = 0;
      for (var i = 1; i < expected.length; i++) {
        if (expected[i] > expected[best]) best = i;
      }
      expect(label, classes[best]);
      expect(confidence, closeTo(expected[best], 1e-6));
      // The golden vector is deliberately ambiguous: top class is
      // UNKNOWN at ~0.89, above the 0.55 gate, so the wrapper agrees.
      final clf = DroneTypeClassifier.fromJson(modelJson);
      final (wLabel, wConf) = clf.classify(x);
      expect(wLabel, 'UNKNOWN');
      expect(wConf, closeTo(0.8911459251595311, 1e-6));
    });

    test('golden vector class order matches the model classes', () {
      final modelJson = jsonDecode(
        File('assets/models/drone_type_clf.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final golden = jsonDecode(
        File('test/drone_type_golden.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(golden['classes'], modelJson['classes']);
      expect(modelJson['feature_names'] as List, hasLength(14));
    });

    test('top probability below 0.55 is forced to UNKNOWN', () {
      // Zero-weight model: uniform 0.25 softmax over all four
      // classes, so the argmax (FIXED_WING, first class) sits at
      // 0.25 — below the gate — and the wrapper must report UNKNOWN.
      final zeroModel = {
        'classes': ['FIXED_WING', 'ONE_WAY_ATTACK', 'SMALL_ROTOR', 'UNKNOWN'],
        'scaler_mean': List<double>.filled(14, 0.0),
        'scaler_scale': List<double>.filled(14, 1.0),
        'layers': [
          {
            'W': List.generate(2, (_) => List<double>.filled(14, 0.0)),
            'b': [0.0, 0.0],
          },
          {
            'W': List.generate(4, (_) => List<double>.filled(2, 0.0)),
            'b': [0.0, 0.0, 0.0, 0.0],
          },
        ],
        'holdout_accuracy': 0.25,
      };
      final clf = DroneTypeClassifier.fromJson(zeroModel);
      final (label, conf) = clf.classify(List<double>.filled(14, 0.0));
      expect(label, 'UNKNOWN');
      expect(conf, closeTo(0.25, 1e-9));
    });
  });

  group('display labels (contract §3a)', () {
    test('each class maps to its UI phrase, never the raw name alone',
        () {
      expect(droneTypeDisplayLabel('FIXED_WING'),
          'Fixed-wing class (ScanEagle/Shadow/V-BAT-like)');
      expect(droneTypeDisplayLabel('ONE_WAY_ATTACK'),
          'One-way attack class (Geran/Shahed-like)');
      expect(droneTypeDisplayLabel('SMALL_ROTOR'),
          'Small rotor class (quad/FPV-like)');
      expect(droneTypeDisplayLabel('UNKNOWN'), 'Type unknown');
    });

    test('formatDroneTypeGuess carries confidence, EST, synthetic mark',
        () {
      expect(formatDroneTypeGuess('FIXED_WING', 0.62),
          'Fixed-wing class (ScanEagle/Shadow/V-BAT-like) — 62% EST (synthetic-trained)');
    });
  });

  group('CrossingEvent ML fields', () {
    test('likelyNoise threshold is exactly 0.50', () {
      CrossingEvent ev(double? score) => CrossingEvent(
            timestamp: DateTime.utc(2026, 12, 9),
            linkKey: 'a → b',
            dipDepth: 8.0,
            durationSecs: 2.0,
            sizeEstimate: 'M',
            noiseScore: score,
          );
      expect(ev(null).likelyNoise, isFalse);
      expect(ev(0.49).likelyNoise, isFalse);
      expect(ev(0.50).likelyNoise, isTrue);
      expect(ev(0.99).likelyNoise, isTrue);
    });

    test('copyWith carries the ML fields through', () {
      final e = CrossingEvent(
        timestamp: DateTime.utc(2026, 12, 9),
        linkKey: 'a → b',
        dipDepth: 8.0,
        durationSecs: 2.0,
        sizeEstimate: 'M',
      ).copyWith(
        droneType: 'FIXED_WING',
        droneTypeConfidence: 0.72,
        noiseScore: 0.31,
      );
      expect(e.droneType, 'FIXED_WING');
      expect(e.droneTypeConfidence, 0.72);
      expect(e.noiseScore, 0.31);
      expect(e.likelyNoise, isFalse);
      // A second copyWith that touches only aiLabel keeps them.
      final e2 = e.copyWith(aiLabel: 'PASSING', aiConfidence: 0.8);
      expect(e2.droneType, 'FIXED_WING');
      expect(e2.noiseScore, 0.31);
    });
  });
}
