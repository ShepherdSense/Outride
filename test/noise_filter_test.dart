/// Tests for the noise filter (contract §2/§3b/§7).
///
/// Extractor expectations are the exact outputs of
/// tools/train_noise_filter.py `extract_features` on the same fixed
/// dip series (verified against the trainer, not hand-computed), so a
/// Dart/Python mirror drift fails here first. The golden test loads
/// the SHIPPED model JSON through the real TinyMlp kernel and checks
/// its probabilities against test/noise_filter_golden.json to 1e-6,
/// mirroring test/ai_golden_test.dart — including the binary-output
/// mapping: sklearn sorts the classes to ["NOISE", "SIGNAL"], the
/// single logistic output models P(SIGNAL), and P(noise) =
/// 1 − P(SIGNAL).
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/noise_filter.dart';
import 'package:outride/services/tiny_ml.dart';

void _expectFeatures(List<double> got, List<double> want) {
  expect(got, hasLength(want.length));
  for (var i = 0; i < want.length; i++) {
    expect(got[i], closeTo(want[i], 1e-9), reason: 'feature $i');
  }
}

void main() {
  group('extractNoiseFeatures mirrors the trainer', () {
    test('fixed dip series matches train_noise_filter.py exactly', () {
      _expectFeatures(
        extractNoiseFeatures(
          dips: [1, 2, 5, 9, 12, 10, 6, 3, 2, 1],
          threshold: 6.0,
          durationSecs: 4.0,
          simulLinks: 3,
          crossDriver: true,
          viaVariance: false,
          direction: 'dip',
        ),
        [
          2.0,
          0.698970004336,
          0.4,
          0.746386767794,
          0.602059991328,
          1.0,
          0.0,
          0.833333333333,
          0.083333333333,
          0.0,
        ],
      );
    });

    test('via_variance and direction_rise are carried, not inferred', () {
      // Same dip series as above, but via the variance channel and a
      // rising direction: only features 6 (via_variance) and 9
      // (direction_rise) move.
      final f = extractNoiseFeatures(
        dips: [1, 2, 5, 9, 12, 10, 6, 3, 2, 1],
        threshold: 6.0,
        durationSecs: 4.0,
        simulLinks: 3,
        crossDriver: true,
        viaVariance: true,
        direction: 'rise',
      );
      expect(f[6], 1.0);
      expect(f[9], 1.0);
      _expectFeatures(f, [
        2.0,
        0.698970004336,
        0.4,
        0.746386767794,
        0.602059991328,
        1.0,
        1.0,
        0.833333333333,
        0.083333333333,
        1.0,
      ]);
    });

    test('rise/fall asymmetry matches the drone-type definition', () {
      // Peak at index 1 of 3: rise = 2, fall = 2 (peak counted on
      // both sides), so asymmetry is 1.0.
      final f = extractNoiseFeatures(
        dips: [1.0, 5.0, 2.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        viaVariance: true,
        direction: 'rise',
      );
      expect(f[7], closeTo(1.0, 1e-9));
      _expectFeatures(f, [
        1.25,
        0.301029995664,
        0.333333333333,
        0.637377200183,
        0.301029995664,
        0.0,
        1.0,
        1.0,
        0.5,
        1.0,
      ]);
    });

    test('edge cases: empty history is zeros, short series works', () {
      expect(
        extractNoiseFeatures(
          dips: [],
          threshold: 6.0,
          durationSecs: 1.0,
          simulLinks: 1,
          crossDriver: false,
          viaVariance: false,
          direction: 'dip',
        ),
        List<double>.filled(10, 0.0),
      );
      final f = extractNoiseFeatures(
        dips: [1.0, 5.0, 2.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        viaVariance: false,
        direction: 'dip',
      );
      expect(f, hasLength(10));
      expect(f.every((v) => v.isFinite), isTrue);
      // n = 1: preN (max(2, n~/5)) is clamped to n, so the pre-window
      // loop never indexes clean[1].
      final one = extractNoiseFeatures(
        dips: [5.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        viaVariance: false,
        direction: 'dip',
      );
      expect(one, hasLength(10));
      expect(one.every((v) => v.isFinite), isTrue);
    });

    test('NaN guards: a NaN dip is treated as 0.0, never propagates',
        () {
      final f = extractNoiseFeatures(
        dips: [1.0, double.nan, 5.0],
        threshold: 4.0,
        durationSecs: 1.0,
        simulLinks: 1,
        crossDriver: false,
        viaVariance: false,
        direction: 'dip',
      );
      expect(f.every((v) => v.isFinite), isTrue);
      _expectFeatures(f, [
        1.25,
        0.301029995664,
        0.333333333333,
        1.080122909673,
        0.301029995664,
        0.0,
        0.0,
        3.0,
        0.125,
        0.0,
      ]);
    });
  });

  group('NoiseFilter wrapper', () {
    test('shipped weights reproduce the golden vector to 1e-6', () {
      final modelJson = jsonDecode(
        File('assets/models/noise_filter.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final golden = jsonDecode(
        File('test/noise_filter_golden.json').readAsStringSync(),
      ) as Map<String, dynamic>;

      final mlp = TinyMlp.fromJson(modelJson);
      final x =
          (golden['x'] as List).map((v) => (v as num).toDouble()).toList();
      final classes = (golden['classes'] as List).map((c) => '$c').toList();
      final expected =
          (golden['probs'] as List).map((v) => (v as num).toDouble()).toList();

      // Binary-output mapping: sklearn sorted the classes to
      // ["NOISE", "SIGNAL"]; the single logistic output models
      // P(SIGNAL), so the golden vector's first entry is P(noise).
      expect(classes, ['NOISE', 'SIGNAL']);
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
      expect(label, 'NOISE');
      expect(confidence, closeTo(expected[0], 1e-6));
      // The wrapper reads P(noise) directly: 1 − P(SIGNAL).
      final filter = NoiseFilter.fromJson(modelJson);
      expect(filter.noiseScore(x),
          closeTo(0.7560091920889497, 1e-6));
      expect(filter.noiseScore(x),
          closeTo(1.0 - probs['SIGNAL']!, 1e-12));
    });

    test('golden vector class order matches the model classes', () {
      final modelJson = jsonDecode(
        File('assets/models/noise_filter.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final golden = jsonDecode(
        File('test/noise_filter_golden.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(golden['classes'], modelJson['classes']);
      expect(modelJson['feature_names'] as List, hasLength(10));
    });

    test('flag threshold constant is 0.50', () {
      expect(kNoiseFlagThreshold, 0.50);
    });
  });
}
