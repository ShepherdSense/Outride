import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/main.dart';
import 'package:outride/models/link_sample.dart';
import 'package:outride/models/tracking.dart';
import 'package:outride/screens/picture_screen.dart';
import 'package:outride/screens/systems_screen.dart';
import 'package:outride/screens/sensors_screen.dart';
import 'package:outride/screens/wifi_web_gate_screen.dart';
import 'package:outride/services/discovery.dart';
import 'package:outride/services/experimental_sensors.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

void main() {
  setUp(() {
    // These tests exercise the sim-fed Picture/Sensors screens, so
    // they store a simulated choice: the fresh-install default is
    // now LIVE (see simulated_mode), and the async settings load
    // would otherwise flip the screens to LIVE mid-test.
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  tearDown(() async {
    // The experimental toggle is a process-wide singleton: leave it
    // OFF for the next test, whatever this one did.
    await experimentalSensors.set(false);
  });

  group('PictureScreen', () {
    testWidgets('idle: PAUSED banner, START action, fleet chip, no events',
        (tester) async {
      // v0.29.2: Picture is taller now (live GPS map card + readout
      // grid + callout above the tail), so the viewport is taller
      // than a phone — ListView builds lazily and the tail must be
      // built for the finds below.
      tester.view.physicalSize = const Size(360, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: PictureScreen(state: state))),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      // Android mission home (360 px default platform): PAUSED is
      // the status chip AND the DIRECT COMMAND badge; fleet moved
      // to Systems (Dec 16), readiness panel carries the verdict.
      expect(find.text('PAUSED'), findsNWidgets(2));
      expect(find.text('PRESS START TO BEGIN MONITORING'), findsOneWidget);
      expect(find.text('START'), findsOneWidget);
      expect(find.text('NOT IN A FLEET'), findsNothing);
      expect(find.text('LAUNCH READINESS'), findsOneWidget);
      expect(find.text('HOLD'), findsOneWidget);
      // v0.29.2: the quiet state is the callout card now, mock
      // sentence case instead of the old shouty panel line. Idle
      // (not polling) shows the paused callout; polling with no
      // events shows the quiet callout.
      expect(find.text('Monitoring paused'), findsOneWidget);
      state.polling = true;
      state.notifyListeners();
      await tester.pump();
      expect(find.text('Perimeter quiet'), findsOneWidget);
      expect(find.text('LATEST EVENTS'), findsOneWidget);
      expect(find.text('NO EVENTS YET'), findsOneWidget);
      // The tired-operator question: with no polling and no events,
      // nothing on the screen claims a detection.
      expect(find.text('POSSIBLE MOVEMENT'), findsNothing);
      expect(find.text('TRACK'), findsNothing);
    });

    testWidgets('POSSIBLE MOVEMENT with disturbed links and no track',
        (tester) async {
      // v0.29.2: taller viewport — the radios/links row sits below
      // the map + grid + callout and ListView builds lazily.
      tester.view.physicalSize = const Size(360, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      // Disturbed link: dip above the 6.0 default threshold, fresh
      // enough to count as live.
      state.polling = true;
      state.history['nodeA → nodeB'] = [
        LinkSample(
          timestamp: DateTime.now(),
          fromNode: 'nodeA',
          toNode: 'nodeB',
          dip: 12.0,
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: PictureScreen(state: state))),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('POSSIBLE MOVEMENT'), findsOneWidget);
      expect(find.text('1 LINK DIRECTION(S) DISTURBED'), findsOneWidget);
      expect(find.text('TRACK'), findsNothing);
      // The diagnostics panel + callout reflect it too (the old
      // radios/links row moved to Systems, Dec 16).
      expect(find.text('DISTURBED LINKS'), findsOneWidget);
      expect(find.textContaining('1 link direction(s) disturbed'),
          findsOneWidget);
    });

    testWidgets('TRACK (red) with an INBOUND track', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      state.polling = true;
      state.history['nodeA → nodeB'] = [
        LinkSample(
          timestamp: DateTime.now(),
          fromNode: 'nodeA',
          toNode: 'nodeB',
          dip: 12.0,
        ),
      ];
      state.track = TrackEstimate(
        timestamp: DateTime.now(),
        x: 50,
        y: 50,
        sizeClass: 'M',
        typeGuess: 'Fast small object — possible small drone',
        typeConfidence: 0.3,
        linksUsed: 3,
        relation: 'INBOUND',
        headingDeg: 45.0,
        speedMps: 1.2,
      );
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: PictureScreen(state: state))),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('TRACK'), findsOneWidget);
      expect(find.textContaining('TRACK — INBOUND'), findsOneWidget);
      expect(find.text('POSSIBLE MOVEMENT'), findsNothing);
      // Red: the banner title carries it (v0.29.2 banner is
      // text-only per the mock — no icon widget is rendered).
      final title = tester.widget<Text>(find.text('TRACK'));
      expect(title.style?.color, OutrideColors.red);
    });

    testWidgets('SEE ALL opens the full crossing-events list with triage',
        (tester) async {
      // Taller than the 800 px default: the nearest-event card is
      // full-height with an event in it, and ListView builds lazily
      // — the tail sits below the fold at phone height. v0.29.2:
      // the live GPS map card + readout grid + callout sit above
      // the tail, so this needs 2400 px now.
      tester.view.physicalSize = const Size(360, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      state.events.add(CrossingEvent(
        timestamp: DateTime.now(),
        linkKey: 'nodeA → nodeB',
        dipDepth: 12.0,
        durationSecs: 4.5,
        sizeEstimate: 'M',
      ));
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: PictureScreen(state: state))),
      );
      await tester.pump();
      expect(find.text('SEE ALL'), findsOneWidget);
      await tester.tap(find.text('SEE ALL'));
      await tester.pump();
      await tester.pump();
      // AppBar title + card header both read CROSSING EVENTS.
      expect(find.text('CROSSING EVENTS'), findsNWidgets(2));
      expect(find.text('ACK 0 · FA 0 · NEW 1'), findsOneWidget);
      expect(find.text('ACK'), findsOneWidget);
      expect(find.text('FALSE ALARM'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Meshtastic card opens RADIOS & MESH LINKS',
        (tester) async {
      // The home radios/links row moved off Home (Dec 16, clean
      // map); RADIOS & MESH LINKS is reached from the Meshtastic
      // sensor card now. Systems carries the connection list.
      tester.view.physicalSize = const Size(360, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SystemsScreen(state: state))),
      );
      await tester.pump();
      expect(find.text('SYSTEMS'), findsOneWidget);
      expect(find.text('RADIOS & NETWORKS'), findsOneWidget);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      await tester.tap(find.text('Meshtastic'));
      await tester.pumpAndSettle();
      // Sensor click opens its on/off + settings sheet first
      // (Dec 16); OPEN INSTRUMENT goes to the screen.
      expect(find.text('OPEN INSTRUMENT'), findsOneWidget);
      await tester.tap(find.text('OPEN INSTRUMENT'));
      await tester.pump();
      await tester.pump();
      expect(find.text('MESH LINKS'), findsOneWidget);
      expect(find.text('NOT POLLING — PRESS START.'), findsOneWidget);
      expect(find.text('NO LINK DATA YET'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('status banner never overflows at 360 px in LIVE or SIM',
        (tester) async {
      // Regression test for the Flexible + FittedBox(scaleDown) fix
      // around 'PERIMETER STATUS': the LIVE chip is one character
      // wider than SIM, and without the shrink-wrap the row overflowed
      // a 360 px phone in LIVE mode (11 px) — the default since
      // v0.29.7. The SIM rendering must stay exactly as before: the
      // label at full size, never scaled down.
      addTearDown(tester.view.reset);
      // PERIMETER STATUS banner is the generic (non-Android,
      // non-Windows-wide) layout; Android mission and the Windows
      // glass stack carry status elsewhere. Pin Linux so the
      // banner under test is the one that renders.
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      Future<AppState> pumpBanner({required bool simulated}) async {
        SharedPreferences.setMockInitialValues({
          'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': simulated}),
        });
        final state = AppState();
        addTearDown(state.dispose);
        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          MaterialApp(
              theme: buildDarkTheme(),
              home: Scaffold(body: PictureScreen(state: state))),
        );
        // Let the async settings load land so the mode under test is
        // the mode asserted, not the constructor default.
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 500)));
        await tester.pump();
        return state;
      }

      // LIVE first: the wider chip is the overflowing case.
      final liveState = await pumpBanner(simulated: false);
      expect(liveState.settings.simulatedMode, isFalse);
      expect(find.text('PERIMETER STATUS'), findsOneWidget);
      expect(find.text('LIVE'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));

      // SIM: same width, no overflow, and the label at full size.
      final simState = await pumpBanner(simulated: true);
      expect(simState.settings.simulatedMode, isTrue);
      expect(find.text('PERIMETER STATUS'), findsOneWidget);
      expect(find.text('SIM'), findsOneWidget);
      expect(tester.takeException(), isNull);
      final labelBox =
          tester.renderObject<RenderBox>(find.text('PERIMETER STATUS'));
      final painter = TextPainter(
        text: TextSpan(
            text: 'PERIMETER STATUS', style: OutrideType.section()),
        textDirection: TextDirection.ltr,
      )..layout();
      expect(labelBox.size.width, closeTo(painter.width, 0.5),
          reason: 'SIM label renders at full size, never scaled down');
      debugDefaultTargetPlatformOverride = null;
    });
  });

  group('SensorsScreen grid (v0.30.1)', () {
    testWidgets('OFF by default: 7 of 12 shown, no EXPERIMENTAL tags',
        (tester) async {
      tester.view.physicalSize = const Size(360, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await experimentalSensors.set(false);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      // Grid cards (title case) — the six non-experimental sensors.
      expect(find.text('Silvus RF Mesh'), findsOneWidget);
      expect(find.text('Meshtastic'), findsOneWidget);
      expect(find.text('Wi-Fi Sensing'), findsOneWidget);
      expect(find.text('Bluetooth'), findsOneWidget);
      expect(find.text('GPS'), findsOneWidget);
      expect(find.text('Camera'), findsOneWidget);
      expect(find.text('Drone'), findsOneWidget);
      expect(find.text('Fetch Ball'), findsNothing);
      expect(find.text('mmWave Radar'), findsNothing);
      expect(find.text('Microphone Array'), findsNothing);
      expect(find.text('Spectrum'), findsNothing);
      expect(find.text('VOXL / Modal AI'), findsNothing);
      expect(find.textContaining('7 of 12 shown'), findsOneWidget);
      expect(find.text('0 of 7 active'), findsOneWidget);
      expect(find.text('EXPERIMENTAL'), findsNothing);
      expect(find.text('Scan for new sensors'), findsOneWidget);
      expect(find.text('Radios & Networks'), findsOneWidget);
    });

    testWidgets(
        'ON: all 12 cards with EXPERIMENTAL tags x5, Fetch copy exact',
        (tester) async {
      tester.view.physicalSize = const Size(360, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      addTearDown(() => experimentalSensors.set(false));
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      expect(find.text('Fetch Ball'), findsNothing);
      await experimentalSensors.set(true);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('Fetch Ball'), findsOneWidget);
      expect(find.text('mmWave Radar'), findsOneWidget);
      expect(find.text('Microphone Array'), findsOneWidget);
      expect(find.text('Spectrum'), findsOneWidget);
      expect(find.text('VOXL / Modal AI'), findsOneWidget);
      expect(find.text('EXPERIMENTAL'), findsNWidgets(5));
      expect(find.textContaining('12 of 12 shown'), findsOneWidget);
      expect(find.text('0 of 12 active'), findsOneWidget);
      // Jeremy's exact words for the Fetch Ball card.
      expect(
          find.text('Thrown sensor for extended object / human detection'),
          findsOneWidget);
    });

    testWidgets('Only connected filter hides Off cards', (tester) async {
      tester.view.physicalSize = const Size(360, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await experimentalSensors.set(false);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      expect(find.text('Silvus RF Mesh'), findsOneWidget);
      // Fresh state: nothing is live, so every card is Off.
      await tester.tap(find.text('Only connected'));
      await tester.pump();
      expect(find.text('No connected sensors.'), findsOneWidget);
      expect(find.text('Silvus RF Mesh'), findsNothing);
      await tester.tap(find.text('Only connected'));
      await tester.pump();
      expect(find.text('Silvus RF Mesh'), findsOneWidget);
      expect(find.text('No connected sensors.'), findsNothing);
    });

    testWidgets('Scan button runs the injected scan; tapping a find adds it',
        (tester) async {
      tester.view.physicalSize = const Size(360, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await experimentalSensors.set(false);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(
                body: SensorsScreen(
              state: state,
              scanRadios: (_) async => [
                const DiscoveredRadio(
                  ip: '172.17.97.182',
                  nodeIds: ['node90550'],
                  nodeNames: ['Test radio'],
                ),
              ],
            ))),
      );
      await tester.pump();
      await tester.tap(find.text('Scan for new sensors'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('SCAN RESULTS'), findsOneWidget);
      expect(find.text('172.17.97.182 (Test radio)'), findsOneWidget);
      await tester.tap(find.text('172.17.97.182 (Test radio)'));
      await tester.pump();
      await tester.pump();
      expect(find.text('ADDED'), findsOneWidget);
      expect(state.radioConfigs.length, 1);
      expect(state.radioConfigs.first.address, '172.17.97.182');
      await tester.tap(find.text('DONE'));
      await tester.pumpAndSettle();
      expect(find.text('SCAN RESULTS'), findsNothing);
    });

    testWidgets('Radios & Networks card opens the RadiosNetworksScreen',
        (tester) async {
      // Tall viewport: the R&N ListView only builds what is in view,
      // and the GL.iNet section sits last (below the fold at 1800).
      tester.view.physicalSize = const Size(360, 4800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await experimentalSensors.set(false);
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      await tester.tap(find.text('Radios & Networks'));
      await tester.pumpAndSettle();
      expect(find.text('GL.INET FIELD HUB'), findsOneWidget);
      expect(find.text('RADIOS'), findsOneWidget);
      expect(find.text('NETWORKS'), findsOneWidget);
    });
  });

  group('WifiWebGateScreen', () {
    testWidgets('gate card renders, no live-looking gauges',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: const WifiWebGateScreen()),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('WiFi scanning is not available on web'),
          findsOneWidget);
      expect(find.text('NOT ON WEB'), findsOneWidget);
    });
  });

  group('Amber filled primary buttons', () {
    test('OutrideButtons.primary is filled warm amber, dark text', () {
      final style = OutrideButtons.primary;
      final bg = style.backgroundColor!.resolve({})!;
      expect(bg, OutrideColors.accent);
      expect((bg.a * 255).round(), 255);
      expect(style.foregroundColor!.resolve({}),
          OutrideColors.background);
      expect(style.side!.resolve({})!.color, OutrideColors.accent);
      // The outline sibling: grey/white, fully transparent fill.
      final outlineBg = OutrideButtons.outline.backgroundColor!.resolve({})!;
      expect((outlineBg.a * 255).round(), 0);
      expect(OutrideButtons.outline.foregroundColor!.resolve({}),
          OutrideColors.onDark);
    });

    test('theme gives every ElevatedButton the amber filled style',
        () {
      final style = buildDarkTheme().elevatedButtonTheme.style!;
      expect(style.backgroundColor!.resolve({}),
          OutrideColors.accent);
      expect(style.foregroundColor!.resolve({}),
          OutrideColors.background);
    });
  });

  group('Four-destination nav', () {
    testWidgets('bottom nav has Map / Systems / Sensors / Settings',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const OutrideApp());
      await tester.pump();
      expect(tester.takeException(), isNull);
      final nav = tester.widget<BottomNavigationBar>(
          find.byType(BottomNavigationBar));
      expect(nav.items.length, 4);
      // Android EUD labels (Dec 18): Home is 'Map' with a map icon.
      expect(find.text('Map'), findsOneWidget);
      expect(find.byIcon(Icons.map_outlined), findsOneWidget);
      expect(find.text('Home'), findsNothing);
      // Systems replaced AI (Jeremy, Dec 16).
      expect(find.text('Systems'), findsOneWidget);
      expect(find.byIcon(Icons.hub), findsOneWidget);
      expect(find.text('AI'), findsNothing);
      expect(find.text('Sensors'), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      // The old eight-tab bar is gone.
      expect(find.text('Alerts'), findsNothing);
      expect(find.text('Beam'), findsNothing);
      expect(find.text('Spectrum'), findsNothing);
    });
  });
}
