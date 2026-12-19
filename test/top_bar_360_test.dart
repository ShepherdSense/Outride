/// Top-bar overflow test (2026-11-23 review fix S15): the
/// EXPERIMENTAL pill + SIMULATED/LIVE pill + OUTRIDE wordmark
/// overflowed a 360 px bar by 81 px before the pill cluster was
/// wrapped in a scale-down FittedBox. The overflow fix previously
/// rested on code reading only — this test pumps the real top bar
/// at 360 px and asserts no overflow and the EXPERIMENTAL pill
/// present.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/main.dart';
import 'package:outride/services/experimental_build.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  // The EXPERIMENTAL pill exists only on the experimental branch
  // (the fix's main.dart); the live v0.32.0 line has no pill, so this
  // test is skipped here and stays live for that branch.
  testWidgets('top bar fits 360 px with the EXPERIMENTAL pill present',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OutrideApp());
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('EXPERIMENTAL'), findsOneWidget);
    expect(find.text('SIMULATED'), findsOneWidget);
    // The wordmark is a RichText ('OUT' + 'RIDE' spans), not a Text
    // widget — find.text does not match it. Match the RichText by
    // its plain text instead.
    final wordmark = find.byWidgetPredicate(
      (w) =>
          w is RichText &&
          w.text.toPlainText() == 'OUTRIDE',
    );
    expect(wordmark, findsOneWidget);
  }, skip: !kIsExperimentalBuild);

  // REVIEW FIX (Dec 2026): the live line had only the skipped
  // experimental variant above, so the 360 px top-bar overflow fix
  // had no live test here. Main-line variant: same 360 px pump, no
  // EXPERIMENTAL pill (live line has none), SIMULATED pill present
  // (mock prefs start simulated), wordmark present, no overflow.
  testWidgets('top bar fits 360 px with no EXPERIMENTAL pill (live line)',
      (tester) async {
    // Android has no top AppBar since Dec 18 (the mission header
    // is the one header, no LIVE/SIM pill) — the 360 px top-bar
    // overflow regression lives on the narrow-Windows shell,
    // which still renders AppTopBar. Pin that platform.
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OutrideApp());
    await tester.pump();
    // Async settings load (secure-storage read first) flips the
    // pill to SIMULATED; fake time alone does not land it, and a
    // fixed real delay flakes under parallel test load — wait
    // for the pill itself, bounded.
    for (var i = 0;
        i < 50 && find.text('SIMULATED').evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    expect(tester.takeException(), isNull);
    expect(find.text('EXPERIMENTAL'), findsNothing);
    expect(find.text('SIMULATED'), findsOneWidget);
    final wordmark = find.byWidgetPredicate(
      (w) =>
          w is RichText &&
          w.text.toPlainText() == 'OUTRIDE',
    );
    expect(wordmark, findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  }, skip: kIsExperimentalBuild);
}
