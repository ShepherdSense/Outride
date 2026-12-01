/// Widget tests for the VOXL / Modal AI GUI: the Sensors grid card
/// (voxl_integration_spec.md §7.6) and the Drone tab VOXL perception
/// panel (§7.7).
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/models/sensor_observation.dart';
import 'package:outride/screens/drone_tab.dart';
import 'package:outride/screens/sensors_screen.dart';
import 'package:outride/services/drone_stream.dart';
import 'package:outride/services/experimental_sensors.dart';
import 'package:outride/services/sensor_protocol.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';

class _FakeDronePlayer implements DronePlayer {
  bool open_ = false;

  @override
  Future<void> open(String url) async {
    open_ = true;
  }

  @override
  Future<void> stop() async {
    open_ = false;
  }

  @override
  bool get isOpen => open_;
  @override
  bool get isPlaying => false;
  @override
  bool get hasError => false;
  @override
  Duration get position => Duration.zero;
  @override
  int get videoWidth => 1280;
  @override
  int get videoHeight => 720;
  @override
  void dispose() {}
}

void _populateVoxlNode(AppState state, DateTime now) {
  final node = VoxlNodeState(sensorId: 'voxl2_starling');
  node.lastAnnounce = VoxlAnnounceObservation(
    sensorId: 'voxl2_starling',
    timestamp: now,
    model: 'Starling 2 Max',
    cameras: const ['hires_small_color'],
    sdk: '1.8.1',
  );
  node.latestStatus = VoxlStatusObservation(
    sensorId: 'voxl2_starling',
    timestamp: now,
    cameras: const ['hires_small_color'],
    tfliteRunning: true,
    model: 'yolov11n',
    sdk: '1.8.1',
  );
  node.latestPose = VoxlPoseObservation(
    sensorId: 'voxl2_starling',
    timestamp: now,
    xM: 12.4,
    yM: -3.1,
    zM: 8.0,
    headingDeg: 137.0,
    speedMps: 2.3,
    quality: 0.85,
    state: VoxlVioState.ok,
  );
  node.lastDetectAt = now;
  node.detectionCount = 1;
  state.voxlNodes['voxl2_starling'] = node;
  state.latestVoxlDetections.add(SensorObservation(
    type: SensorObsType.detect,
    sensorId: 'voxl2_starling',
    timestamp: now,
    detectLabel: 'person',
    confidence: 0.82,
    bearingDeg: 137.0,
    bearingRelDeg: 12.5,
    detectCam: 'hires_small_color',
  ));
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  tearDown(() async {
    await experimentalSensors.set(false);
  });

  group('VOXL Sensors grid card', () {
    testWidgets('hidden while experimental sensors are OFF',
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
      expect(find.text('VOXL / Modal AI'), findsNothing);
      expect(find.textContaining('6 of 11 shown'), findsOneWidget);
    });

    testWidgets('shown with EXPERIMENTAL tag when ON; Off with no node',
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
      await experimentalSensors.set(true);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('VOXL / Modal AI'), findsOneWidget);
      expect(
          find.text('Drone cameras as a team sensor — detections + VIO pose'),
          findsOneWidget);
      expect(find.text('EXPERIMENTAL'), findsNWidgets(5));
      expect(find.textContaining('11 of 11 shown'), findsOneWidget);
      // No node announced: the card reads Off (nothing active).
      expect(find.text('0 of 11 active'), findsOneWidget);
    });

    testWidgets('Connected with a fresh node', (tester) async {
      tester.view.physicalSize = const Size(360, 1800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      addTearDown(() => experimentalSensors.set(false));
      final state = AppState();
      addTearDown(state.dispose);
      _populateVoxlNode(state, DateTime.now());
      await tester.pumpWidget(
        MaterialApp(
            theme: buildDarkTheme(),
            home: Scaffold(body: SensorsScreen(state: state))),
      );
      await tester.pump();
      await experimentalSensors.set(true);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('VOXL / Modal AI'), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.text('1 of 11 active'), findsOneWidget);
      // The card's tap opens DroneTab, but that is not exercised
      // here: the real tab constructs a MediaKit player, whose
      // native library is unavailable in the test VM (see
      // drone_stream_test.dart, which always injects a fake
      // player). The tab itself is covered by the DroneTab group
      // below with the fake player.
    });
  });

  group('DroneTab VOXL perception panel', () {
    Future<void> pumpTab(
        WidgetTester tester, AppState state, _FakeDronePlayer fake) async {
      // Tall viewport so the ListView builds the whole tab
      // (the VOXL panel sits below the video surface and the
      // airframe panel). Width 800: the tab has a pre-existing
      // 88 px header overflow at 360 px width that predates this
      // panel (verified by pumping the tab at 360 with the panel
      // removed); the existing drone_stream_test.dart likewise
      // pumps at the default 800 width.
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildDarkTheme(),
        home: Scaffold(
          body: DroneTab(state: state, playerFactory: () => fake),
        ),
      ));
      await tester.pump();
    }

    testWidgets('empty state: no node announced + honesty banner',
        (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      final fake = _FakeDronePlayer();
      await pumpTab(tester, state, fake);
      expect(tester.takeException(), isNull);
      expect(find.text('VOXL PERCEPTION (MODAL AI)'), findsOneWidget);
      expect(find.textContaining('NO VOXL NODE ANNOUNCED'), findsOneWidget);
      expect(find.textContaining('START THE BRIDGE ON THE VOXL BOARD'),
          findsOneWidget);
      // Honesty banner is always visible.
      expect(find.textContaining('PERCEPTION DATA ONLY'), findsOneWidget);
      expect(find.textContaining('MODEL LABELS, NOT CONFIRMED'),
          findsOneWidget);
      expect(find.textContaining('RELATIVE TO TAKEOFF, NOT GPS'),
          findsOneWidget);
      // The existing VIEWER ONLY footer stays.
      expect(find.textContaining('VIEWER ONLY'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('populated: node line, cameras, detections, pose',
        (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      _populateVoxlNode(state, DateTime.now());
      final fake = _FakeDronePlayer();
      await pumpTab(tester, state, fake);
      expect(tester.takeException(), isNull);
      expect(find.text('VOXL PERCEPTION (MODAL AI)'), findsOneWidget);
      expect(find.textContaining('voxl2_starling'), findsOneWidget);
      expect(find.textContaining('Starling 2 Max'), findsOneWidget);
      expect(find.text('Connected'), findsOneWidget);
      expect(find.textContaining('hires_small_color'), findsWidgets);
      expect(find.textContaining('MODEL: yolov11n'), findsOneWidget);
      expect(find.textContaining('TFLITE: RUNNING'), findsOneWidget);
      expect(find.textContaining('MODEL: person'), findsOneWidget);
      expect(find.textContaining('82%'), findsOneWidget);
      expect(find.textContaining('137°'), findsOneWidget);
      expect(find.textContaining('VIO RELATIVE TO TAKEOFF'), findsOneWidget);
      expect(find.textContaining('QUALITY 85%'), findsOneWidget);
      expect(find.textContaining('STATE OK'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('FAILED VIO shows the not-usable line', (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      final now = DateTime.now();
      _populateVoxlNode(state, now);
      state.voxlNodes['voxl2_starling']!.latestPose = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: now,
        xM: 0.0,
        yM: 0.0,
        zM: 0.0,
        quality: 0.12,
        state: VoxlVioState.failed,
      );
      final fake = _FakeDronePlayer();
      await pumpTab(tester, state, fake);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('VIO FAILED'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('nose-relative bearing renders when absolute is unknown',
        (tester) async {
      final state = AppState();
      addTearDown(state.dispose);
      final now = DateTime.now();
      _populateVoxlNode(state, now);
      state.latestVoxlDetections.clear();
      state.latestVoxlDetections.add(SensorObservation(
        type: SensorObsType.detect,
        sensorId: 'voxl2_starling',
        timestamp: now,
        detectLabel: 'car',
        confidence: 0.65,
        bearingRelDeg: 12.0,
        detectCam: 'tracking_front',
      ));
      final fake = _FakeDronePlayer();
      await pumpTab(tester, state, fake);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('REL 12° FROM NOSE'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
