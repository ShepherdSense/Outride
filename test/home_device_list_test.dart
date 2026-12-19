import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/screens/picture_screen.dart';
import 'package:outride/screens/systems_screen.dart';
import 'package:outride/services/home_discovery.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  // The connection list moved from Home to Systems (Dec 16:
  // Home is a clean map + status). pumpHome still pumps Home for
  // the START tests; the list tests pump Systems, where
  // HomeDeviceList lives now.
  Future<AppState> pumpHome(WidgetTester tester,
      {bool systems = false}) async {
    tester.view.physicalSize = const Size(360, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final state = AppState();
    // Backup only: the binding's timer check runs at the end of the
    // test BODY, before tearDowns — so each test also disposes the
    // state explicitly as its last line (dispose is idempotent).
    addTearDown(state.dispose);
    // Discovery starts from the app shell in production, not the
    // constructor — start it explicitly here (its timers are why
    // each test disposes the state in-body, above).
    state.startHomeDiscovery();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(
            body: systems
                ? SystemsScreen(state: state)
                : PictureScreen(state: state)),
      ),
    );
    await tester.pump();
    // Let the async settings load land (secure-storage read
    // first): simulated mode gates the simulated BLE scan source.
    // Bounded wait on the flag itself, not a fixed delay.
    for (var i = 0; i < 50 && !state.settings.simulatedMode; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
    return state;
  }

  Future<void> scrollToList(WidgetTester tester) async {
    await tester.scrollUntilVisible(find.text('CONNECTIONS'), 300);
    await tester.pump();
  }

  group('Home map + Systems connection list', () {
    testWidgets('map loads first on Home, START in direct command, '
        'connection list lives in Systems', (tester) async {
      final state = await pumpHome(tester);

      // Android mission home: map first, START below it in the
      // DIRECT COMMAND panel, no connection list on Home.
      expect(find.text('LIVE GPS MAP'), findsOneWidget);
      expect(find.text('START'), findsOneWidget);
      final startDy = tester.getCenter(find.text('START')).dy;
      final mapDy = tester.getCenter(find.text('LIVE GPS MAP')).dy;
      expect(mapDy, lessThan(startDy));
      expect(find.text('CONNECTIONS'), findsNothing);

      // Systems lists every connection.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: SystemsScreen(state: state)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await scrollToList(tester);
      expect(find.text('CONNECTIONS'), findsOneWidget);
      expect(find.text('DEVICES'), findsOneWidget);
      // 'BLUETOOTH' is both the section title and the pre-scan row.
      expect(find.text('BLUETOOTH'), findsWidgets);
      expect(find.text('WI-FI'), findsOneWidget);
      // Bluetooth is scan-only: the list offers the tap, not a dead row.
      expect(find.textContaining('Bluetooth only advertises'),
          findsOneWidget);
      // Wi-Fi sensing is off by default: one tap to start it.
      expect(find.textContaining('Wi-Fi sensing is off'), findsOneWidget);
      expect(state.polling, isFalse);
      state.dispose();
    });

    testWidgets('START turns green while running, back to START on stop',
        (tester) async {
      final state = await pumpHome(tester);

      await tester.tap(find.text('START'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(state.polling, isTrue);
      expect(find.text('RUNNING — TAP TO STOP'), findsOneWidget);
      final button = tester.widget<ElevatedButton>(
        find.ancestor(
          of: find.text('RUNNING — TAP TO STOP'),
          matching: find.byType(ElevatedButton),
        ),
      );
      expect(button.style?.backgroundColor?.resolve({}),
          OutrideColors.green);

      await tester.tap(find.text('RUNNING — TAP TO STOP'));
      await tester.pump();
      expect(state.polling, isFalse);
      expect(find.text('START'), findsOneWidget);
      state.dispose();
    });

    testWidgets('remembered rows show their real ports', (tester) async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
        'rf_sentry_known_devices_v1': KnownDeviceStore.encode([
          const KnownDevice(
            familyId: 'silvus',
            address: '172.17.97.182',
            label: 'SILVUS USB (AUTO)',
            role: 'RF TRIPWIRE',
            transport: 'USB',
            port: 'USB · 172.17.97.182',
          ),
          const KnownDevice(
            familyId: 'voxl',
            address: 'voxl2_starling',
            label: 'VOXL2_STARLING',
            role: 'PERCEPTION (DETECT + VIO)',
            transport: 'UDP ANNOUNCE',
            port: 'UDP 49160',
          ),
        ]),
      });
      final state = await pumpHome(tester, systems: true);
      await scrollToList(tester);
      expect(find.text('PORT USB · 172.17.97.182'), findsOneWidget);
      // Remembered VOXL row + the standing AIRSPACE and
      // remoteid-sentinel bridge rows share UDP 49160.
      expect(find.text('PORT UDP 49160'), findsNWidgets(3));
      expect(find.text('SILVUS USB (AUTO)'), findsOneWidget);
      expect(find.text('VOXL2_STARLING'), findsOneWidget);
      state.dispose();
    });

    testWidgets('ADD FETCH BALL adds FETCH + SENSOR BUS from Systems',
        (tester) async {
      final state = await pumpHome(tester, systems: true);
      await scrollToList(tester);
      expect(find.text('ADD FETCH BALL'), findsOneWidget);

      await tester.tap(find.text('ADD FETCH BALL'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(
        state.radioConfigs.where((c) => c.driverId == 'fetch').length,
        1,
      );
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );
      await scrollToList(tester);
      expect(find.text('FETCH BALL'), findsOneWidget);
      expect(find.text('ADD FETCH BALL'), findsNothing);
      state.dispose();
    });

    testWidgets('placeholder ports render bare, real ports keep the '
        'PORT prefix', (tester) async {
      final state = await pumpHome(tester, systems: true);
      await scrollToList(tester);
      // Bluetooth pre-scan row and Wi-Fi-sensing-off row carry
      // placeholders, not ports (S6b).
      expect(find.text('PORT BLE'), findsNothing);
      expect(find.text('BLE'), findsOneWidget);
      expect(find.text('PORT ON-DEVICE'), findsNothing);
      expect(find.text('ON-DEVICE'), findsOneWidget);
      state.dispose();
    });

    testWidgets('SCAN BLUETOOTH lists advertisers with BLE addresses',
        (tester) async {
      final state = await pumpHome(tester, systems: true);
      await scrollToList(tester);

      // Two SCAN BLUETOOTH buttons exist (action row + the BLE
      // section row); both run the same one-tap scan — tap the
      // action row's.
      await tester.tap(find.text('SCAN BLUETOOTH').first);
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(find.text('Phone-7A2'), 300);
      await tester.pump();
      expect(find.text('Phone-7A2'), findsOneWidget);
      expect(find.text('PORT BLE aa:bb:cc:dd:ee:11'), findsOneWidget);
      expect(find.text('SEEN'), findsWidgets);
      state.dispose();
    });
  });
}
