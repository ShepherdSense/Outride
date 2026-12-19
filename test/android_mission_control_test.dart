import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:outride/screens/picture_screen.dart';
import 'package:outride/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/theme.dart';
import 'package:outride/utils/shell_layout.dart';

void main() {
  test('Android mission gate, Windows hub separate', () {
    expect(outrideIsAndroid(TargetPlatform.android), isTrue);
    expect(outrideIsAndroid(TargetPlatform.windows), isFalse);
    expect(outrideWindowsHub(width: 1400, platform: TargetPlatform.android),
        isFalse);
    expect(outrideShellFor(width: 1400, platform: TargetPlatform.android),
        OutrideShell.bottomNav);
  });
  test('Android mission cyan/dark no amber accent', () {
    final t = buildDarkTheme(androidMission: true);
    expect(t.bottomNavigationBarTheme.selectedItemColor,
        OutrideColors.missionAccent);
    expect(t.colorScheme.secondary, OutrideColors.missionAccent);
    expect(t.colorScheme.secondary, isNot(OutrideColors.amber));
    expect(t.scaffoldBackgroundColor, OutrideColors.missionBg);
  });

  testWidgets('Android mission home renders 360px panels', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true})
    });
    tester.view.physicalSize = const Size(360, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final state = AppState();
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
        theme: buildDarkTheme(androidMission: true),
        home: Scaffold(body: PictureScreen(state: state))));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('MISSION CONTROL · PROTECT THE HERD'), findsOneWidget);
    expect(find.text('LAUNCH READINESS'), findsOneWidget);
    expect(find.text('DIAGNOSTICS'), findsOneWidget);
    expect(find.text('LINK TOPOLOGY'), findsOneWidget);
    expect(find.text('DIRECT COMMAND'), findsOneWidget);
    expect(find.text('LATEST EVENTS'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}
