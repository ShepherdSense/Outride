import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/main.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';

// Jeremy, Dec 18: the sensor sheet's OPEN INSTRUMENT button sat
// 3/4 behind the Android navigation dock. With a 48px bottom
// system inset, the button (and the bottom nav) must end above it.
void main() {
  testWidgets('sensor sheet button clears Android nav dock', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true})
    });
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(bottom: 48);
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const OutrideApp());
    await tester.pump(const Duration(milliseconds: 300));
    // Bottom nav itself must sit above the dock.
    final nav = tester.getRect(find.byType(BottomNavigationBar));
    expect(nav.bottom, lessThanOrEqualTo(844 - 48 + 0.5));
    await tester.tap(find.text('Sensors').last);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.scrollUntilVisible(find.text('Drone'), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('Drone'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final btn = find.text('OPEN INSTRUMENT');
    expect(btn, findsOneWidget);
    final rect = tester
        .getRect(find.ancestor(of: btn, matching: find.byType(FilledButton)));
    expect(rect.bottom, lessThanOrEqualTo(844 - 48 + 0.5),
        reason: 'OPEN INSTRUMENT hidden behind nav dock: $rect');
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });
}
