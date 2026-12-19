/// Regression test for the preN clamp fix in
/// `lib/services/ai_classifier.dart` (`extractDisturbanceFeatures`).
///
/// `preN` was `max(2, n ~/ 5)` with no upper bound, so a dip list shorter
/// than 2 samples made the pre-baseline loops read past the end of the
/// list (`dips[1]` on a 1-sample list). The shipped caller always passes
/// at least 4 samples, but the extractor is public API and must not
/// throw on short input. The fix clamps it: `min(n, max(2, n ~/ 5))`.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/ai_classifier.dart';

void main() {
  group('extractDisturbanceFeatures short dip lists', () {
    test('does not overrun on 1..10 samples and returns 10 features',
        () {
      for (final n in [1, 2, 3, 4, 5, 9, 10]) {
        final features = extractDisturbanceFeatures(
          dips: List<double>.filled(n, 0.5),
          threshold: 0.3,
          durationSecs: 1.0,
          simulLinks: 1,
          crossDriver: false,
          meshLinks: 1,
        );
        expect(features.length, 10);
        expect(features.every((f) => f.isFinite), isTrue);
      }
    });

    test('1-sample list uses the single sample as its own baseline', () {
      final features = extractDisturbanceFeatures(
        dips: [0.8],
        threshold: 0.3,
        durationSecs: 0.5,
        simulLinks: 0,
        crossDriver: false,
        meshLinks: 0,
      );
      // preStd of a single sample is 0, so feature 8 (preStd/threshold)
      // must be exactly 0 rather than NaN or an out-of-range read.
      expect(features[8], 0.0);
    });
  });
}
