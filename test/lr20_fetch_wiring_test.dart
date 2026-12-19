/// LR20 / Fetch app-wiring tests (Dec 2026):
///
/// 1. The LR20 bridge's BINARY datagram reaches the SENSOR BUS driver
///    as a SensorObservation and corroborates a track by exactly
///    +0.10 within 12 m — never more, never outside the radius, never
///    without a fix (no geometry, no vote).
/// 2. The Settings → Radios per-radio Switch actually starts/stops
///    the Fetch poller while polling is running.
/// 3. The Add Radio form accepts address-less drivers (FETCH, SENSOR
///    BUS, ESP32, CAMERA) with an empty address, still rejects an
///    empty address for drivers that need one, and adding FETCH also
///    adds SENSOR BUS once.
/// 4. The Fetch screen status card shows the UNTRUSTED chip once LR20
///    events have arrived.
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/models/sensor_observation.dart';
import 'package:outride/models/tracking.dart';
import 'package:outride/screens/fetch_screen.dart';
import 'package:outride/screens/radios_networks_screen.dart';
import 'package:outride/screens/settings.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/services/generic_sensor_driver.dart';
import 'package:outride/services/radio_driver.dart';
import 'package:outride/services/sensor_protocol.dart';
import 'package:outride/services/tripwire.dart';
import 'package:outride/state/app_state.dart';
import 'package:outride/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

TrackEstimate _track({double x = 5, double y = 0}) => TrackEstimate(
      timestamp: DateTime.now(),
      x: x,
      y: y,
      sizeClass: 'M',
      typeGuess: 'test',
      typeConfidence: 0.3,
      linksUsed: 2,
      relation: 'UNKNOWN',
    );

/// One LR20 bridge datagram, as sent to UDP 49160.
Map<String, dynamic> _lr20Binary({
  bool triggered = true,
  bool mmwaveTrip = true,
  bool includePosition = true,
}) {
  final m = <String, dynamic>{
    'type': 'sensor_obs',
    'obs': 'BINARY',
    'sensor': 'lr20:fetch-ball',
    'triggered': triggered,
    'zone': 'fetch-ball',
    'zone_label': 'fetch-ball mmwave',
    // Live bridge time: SensorProtocol honors `t` as the observation
    // timestamp, and the bus prunes observations older than 10 min —
    // a fixed old `t` would make every datagram vanish on ingest.
    't': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'mag_g': 1.02,
    'mic_rms': 31772.0,
    'ble_nearby': 15,
    'wifi_beacons': 3,
    'sats': 7,
    'lora': 'LR20',
    'accel_trip': false,
    'mic_trip': false,
    'mmwave_trip': mmwaveTrip,
    'ble_trip': false,
    'wifi_trip': false,
    'source': 'lr20-fetch',
    'trust': 'untrusted',
  };
  if (includePosition) {
    // Sensor at the field origin: a track 5 m east is inside 12 m.
    m['lat'] = 35.0;
    m['lon'] = -79.0;
  }
  return m;
}


void main() {
  group('LR20 BINARY corroboration (SENSOR BUS path)', () {
    test('triggered within 12 m corroborates by exactly +0.10', () {
      final r = SensorProtocol.parseUdpJson(_lr20Binary());
      final o = r.observation;
      expect(o, isNotNull);
      expect(o!.type, SensorObsType.binary);
      expect(o.triggered, isTrue);
      expect(o.untrusted, isTrue);
      expect(o.sensorLat, closeTo(35.0, 1e-9));
      final c = o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0);
      expect(c.boost, 0.10);
    });

    test('triggered outside 12 m corroborates nothing', () {
      final o = SensorProtocol.parseUdpJson(_lr20Binary()).observation!;
      final c =
          o.corroborationFor(_track(x: 50, y: 0), sensorX: 0, sensorY: 0);
      expect(c.boost, 0);
    });

    test('untriggered BINARY corroborates nothing', () {
      final o = SensorProtocol.parseUdpJson(
              _lr20Binary(triggered: false, mmwaveTrip: false))
          .observation!;
      expect(o.triggered, isFalse);
      final c = o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0);
      expect(c.boost, 0);
    });

    test('no-fix BINARY carries no sensor position — no geometry, '
        'no vote', () {
      final o = SensorProtocol.parseUdpJson(
              _lr20Binary(includePosition: false))
          .observation!;
      expect(o.sensorLat, isNull);
      expect(o.sensorLon, isNull);
      // corroborationFor itself cannot tell a missing position from
      // a far one; the app merger skips observations with no
      // sensorLat/sensorLon before calling it (see
      // _mergeTrackConfidence). Assert the precondition here.
    });

    test('untrusted triggered LR20 BINARY: observation yes, virtual '
        'tripwire link NO — regression (a spoofed LoRa packet must '
        'not fabricate a detection)', () async {
      final d = GenericSensorDriver();
      d.datagramForTest(jsonEncode(_lr20Binary()));
      expect(d.ingestedCount, 1);
      final o = d.latestPerSensor()['lr20:fetch-ball'];
      expect(o, isNotNull);
      expect(o!.triggered, isTrue);
      expect(o.untrusted, isTrue);
      // Corroboration still applies: +0.10 within 12 m.
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
      // But poll() emits no virtual link for this sensor, so the
      // tripwire never sees it.
      final links = await d.poll();
      expect(
          links.where(
              (l) => l.toNode == 'sensor:lr20:fetch-ball:binary'),
          isEmpty);
      d.dispose();
    });

    test('reviewer proof, re-run: quiet baseline then a triggered '
        'LR20 BINARY produces NO tripwire event', () async {
      final d = GenericSensorDriver();
      // Defaults: dipThreshold 6.0, confirmPolls 2 — the exact
      // configuration the reviewer used to confirm the bug.
      final tripwire = Tripwire();
      // 15 quiet polls build the baseline (pre-fix this link existed
      // at snr 0; post-fix there is no link at all).
      for (var i = 0; i < 15; i++) {
        d.datagramForTest(jsonEncode(
            _lr20Binary(triggered: false, mmwaveTrip: false)));
        for (final s in await d.poll()) {
          tripwire.process(s);
        }
      }
      expect(tripwire.drainEvents(), isEmpty);
      // Now the spoofed trigger, twice (past confirmPolls).
      for (var i = 0; i < 2; i++) {
        d.datagramForTest(jsonEncode(_lr20Binary()));
        for (final s in await d.poll()) {
          tripwire.process(s);
        }
      }
      expect(tripwire.drainEvents(), isEmpty);
      d.dispose();
    });

    test('trusted BINARY still emits the -20 virtual tripwire link '
        'and confirms through it (the gate is trust, not a blanket '
        'removal)', () async {
      final d = GenericSensorDriver();
      final tripwire = Tripwire();
      final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      Map<String, dynamic> pir(bool on) => {
            'type': 'sensor_obs',
            'obs': 'BINARY',
            'sensor': 'pir1',
            // No `trust` field: a local sensor is trusted by default.
            'triggered': on,
            't': nowUnix,
          };
      for (var i = 0; i < 15; i++) {
        d.datagramForTest(jsonEncode(pir(false)));
        for (final s in await d.poll()) {
          tripwire.process(s);
        }
      }
      expect(tripwire.drainEvents(), isEmpty);
      // The -20 link exists for the trusted sensor…
      d.datagramForTest(jsonEncode(pir(true)));
      final links = await d.poll();
      final bin =
          links.firstWhere((l) => l.toNode == 'sensor:pir1:binary');
      expect(bin.snr, -20.0);
      // …and the tripwire confirms on it.
      for (final s in links) {
        tripwire.process(s);
      }
      d.datagramForTest(jsonEncode(pir(true)));
      for (final s in await d.poll()) {
        tripwire.process(s);
      }
      final events = tripwire.drainEvents();
      expect(events.length, 1);
      expect(events.first.linkKey, contains('pir1'));
      d.dispose();
    });

    test('same BINARY shape marked untrusted emits no virtual link',
        () async {
      final d = GenericSensorDriver();
      final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'BINARY',
        'sensor': 'pir9',
        'triggered': true,
        'trust': 'untrusted',
        't': nowUnix,
      }));
      final o = d.latestPerSensor()['pir9'];
      expect(o, isNotNull);
      expect(o!.triggered, isTrue);
      expect(o.untrusted, isTrue);
      final links = await d.poll();
      expect(
          links.where((l) => l.toNode == 'sensor:pir9:binary'), isEmpty);
      d.dispose();
    });

    test('triggered:true + all five bools false + bfi_trip:true '
        'trips NEITHER path (bus derives from the bools)', () async {
      final m = _lr20Binary(triggered: true, mmwaveTrip: false)
        ..['bfi_trip'] = true
        ..['bfi_armed'] = true
        ..['bfi_rate_hz'] = 4.5;
      // Bus path: derived from the bools → quiet, no corroboration.
      final o = SensorProtocol.parseUdpJson(m).observation;
      expect(o, isNotNull);
      expect(o!.triggered, isFalse);
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0);
      // Fetch path: the same bools give the same verdict.
      final e = FetchEvent.tryParseBinaryJson(m);
      expect(e, isNotNull);
      expect(e!.anyTrip, isFalse);
      expect(e.trippedSensors, isEmpty);
      // And the driver emits no virtual link for it either.
      final d = GenericSensorDriver();
      d.datagramForTest(jsonEncode(m));
      expect(d.latestPerSensor()['lr20:fetch-ball']!.triggered, isFalse);
      final links = await d.poll();
      expect(
          links.where(
              (l) => l.toNode == 'sensor:lr20:fetch-ball:binary'),
          isEmpty);
      d.dispose();
    });

    test('triggered:false + mmwave true derives triggered on the bus',
        () {
      final o = SensorProtocol.parseUdpJson(
              _lr20Binary(triggered: false, mmwaveTrip: true))
          .observation;
      expect(o, isNotNull);
      expect(o!.triggered, isTrue);
    });

    test('GenericSensorDriver ignores the BFI extras for trips', () {
      final d = GenericSensorDriver();
      // triggered:false, every trip bool false, only bfi_trip true.
      // If BFI ever leaked into the trip decision this would read
      // triggered — it must stay quiet.
      final m = _lr20Binary(triggered: false, mmwaveTrip: false)
        ..['bfi_trip'] = true
        ..['bfi_armed'] = true
        ..['bfi_rate_hz'] = 4.5;
      d.datagramForTest(jsonEncode(m));
      expect(d.latestPerSensor()['lr20:fetch-ball']!.triggered, isFalse);
      d.dispose();
    });
  });

  group('untrusted corroboration cap (review fix)', () {
    test('untrusted RANGE caps at +0.10 (uncapped it would be +0.25)',
        () {
      final trusted = SensorObservation(
        type: SensorObsType.range,
        sensorId: 'lidar-1',
        timestamp: DateTime.now(),
        distanceM: 5.0,
      );
      expect(
          trusted
              .corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.25);
      final untrusted = SensorObservation(
        type: SensorObsType.range,
        sensorId: 'lidar-1',
        timestamp: DateTime.now(),
        distanceM: 5.0,
        untrusted: true,
      );
      expect(
          untrusted
              .corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
    });

    test('untrusted BEARING caps at +0.10 (uncapped +0.20)', () {
      final o = SensorObservation(
        type: SensorObsType.bearing,
        sensorId: 'micarray-1',
        timestamp: DateTime.now(),
        bearingDeg: 90.0,
        confidence: 1.0,
        untrusted: true,
      );
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
    });

    test('untrusted MOTION caps at +0.10 (uncapped +0.15)', () {
      final o = SensorObservation(
        type: SensorObsType.motion,
        sensorId: 'cam-1',
        timestamp: DateTime.now(),
        zone: '3',
        untrusted: true,
      );
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
    });

    test('untrusted DETECT caps at +0.10 (uncapped +0.15)', () {
      final o = SensorObservation(
        type: SensorObsType.detect,
        sensorId: 'voxl-1',
        timestamp: DateTime.now(),
        detectLabel: 'person',
        confidence: 1.0,
        bearingDeg: 90.0,
        untrusted: true,
      );
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
    });

    test('untrusted BINARY stays +0.10 — the cap changes nothing there',
        () {
      final o = SensorProtocol.parseUdpJson(_lr20Binary()).observation!;
      expect(
          o.corroborationFor(_track(x: 5, y: 0), sensorX: 0, sensorY: 0)
              .boost,
          0.10);
    });
  });

  group('untrusted observation must not silence a trusted sensor '
      '(review fix)', () {
    test('spoofed untrusted ENERGY for a trusted PIR id leaves the '
        'PIR tripwire link alive', () async {
      final d = GenericSensorDriver();
      final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // Trusted PIR, triggered: the -20 virtual link exists.
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'BINARY',
        'sensor': 'pir1',
        'triggered': true,
        't': nowUnix,
      }));
      var links = await d.poll();
      expect(
          links
              .where((l) => l.toNode == 'sensor:pir1:binary')
              .single
              .snr,
          -20.0);
      // Spoofed untrusted ENERGY for the SAME id overwrites _latest
      // but must not evict the trusted binary link state.
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'ENERGY',
        'sensor': 'pir1',
        'level_db': -50.0,
        'trust': 'untrusted',
        't': nowUnix,
      }));
      expect(d.latestPerSensor()['pir1']!.type, SensorObsType.energy);
      expect(d.latestPerSensor()['pir1']!.untrusted, isTrue);
      links = await d.poll();
      expect(
          links
              .where((l) => l.toNode == 'sensor:pir1:binary')
              .single
              .snr,
          -20.0);
      d.dispose();
    });

    test('a TRUSTED ENERGY for the same id still retires the PIR link '
        '(the prune is trust-gated, not removed)', () async {
      final d = GenericSensorDriver();
      final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'BINARY',
        'sensor': 'pir1',
        'triggered': true,
        't': nowUnix,
      }));
      expect(
          (await d.poll())
              .where((l) => l.toNode == 'sensor:pir1:binary'),
          hasLength(1));
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'ENERGY',
        'sensor': 'pir1',
        'level_db': -50.0,
        't': nowUnix,
      }));
      final links = await d.poll();
      expect(
          links.where((l) => l.toNode == 'sensor:pir1:binary'), isEmpty);
      expect(
          links.where((l) => l.toNode == 'sensor:pir1:energy'),
          hasLength(1));
      d.dispose();
    });
  });

  group('Fetch enable/disable toggle (Settings → Radios Switch)', () {
    test('disabling stops the Fetch poller; enabling restarts it '
        'while polling', () async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      state.settings.simulatedMode = false;
      state.radioConfigs.add(RadioConfig(
          driverId: 'fetch', address: '', label: 'FETCH'));
      state.start();
      for (var i = 0; i < 20 && !state.hasFetchDriver; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(state.hasFetchDriver, isTrue);

      await state.setRadioEnabled(0, false);
      expect(state.hasFetchDriver, isFalse);
      expect(state.fetchDriver, isNull);

      await state.setRadioEnabled(0, true);
      for (var i = 0; i < 20 && !state.hasFetchDriver; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(state.hasFetchDriver, isTrue);
      state.stop();
      expect(state.hasFetchDriver, isFalse);
    });
  });

  group('Add Radio form: address-less drivers', () {
    // Rebase note (v0.32.0): the Add Radio form moved out of Settings
    // into RadiosNetworksScreen (Settings keeps only a link row), so
    // these tests pump that screen directly. Same error-trap rig as
    // settings_radios_360_test.dart: pumping the whole screen trips
    // the known pre-existing SwitchListTile background assertion; a
    // NEW failure mode must still surface in `other`.
    Future<(AppState, void Function())> pumpRadios(
        WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      final captured = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        captured.add(d);
        old?.call(d);
      };
      addTearDown(() => FlutterError.onError = old);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: RadiosNetworksScreen(state: state),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      while (tester.takeException() != null) {}
      return (state, () {
        for (final d in captured) {
          if ('${d.exception}'.contains('overflowed')) {
            fail('radios overflow: ${d.exception}');
          }
          if (!'${d.exception}'.contains('ink splashes')) {
            fail('unexpected error: ${d.exception}');
          }
        }
      });
    }

    // SettingsScreen only for the footer-tagline test below.
    Future<(AppState, void Function())> pumpSettings(
        WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      final captured = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = (d) {
        captured.add(d);
        old?.call(d);
      };
      addTearDown(() => FlutterError.onError = old);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: SettingsScreen(state: state)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      while (tester.takeException() != null) {}
      return (state, () {
        for (final d in captured) {
          if ('${d.exception}'.contains('overflowed')) {
            fail('radios overflow: ${d.exception}');
          }
          if (!'${d.exception}'.contains('ink splashes')) {
            fail('unexpected error: ${d.exception}');
          }
        }
      });
    }

    Future<void> selectDriver(
        WidgetTester tester, String label) async {
      await tester.tap(
          find.widgetWithText(DropdownButtonFormField<String>, 'SILVUS'));
      await tester.pump();
      await tester.tap(find.text(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      while (tester.takeException() != null) {}
    }

    testWidgets('FETCH adds with an empty address, and SENSOR BUS '
        'comes with it once', (tester) async {
      final (state, checkErrors) = await pumpRadios(tester);
      expect(find.text('NO RADIOS CONFIGURED.'), findsOneWidget);
      await selectDriver(tester, 'FETCH (throwable sensor ball)');
      expect(find.textContaining('NO ADDRESS NEEDED'), findsOneWidget);
      await tester.tap(find.text('Add radio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      while (tester.takeException() != null) {}
      expect(state.radioConfigs.length, 2);
      expect(state.radioConfigs.map((c) => c.driverId),
          containsAll(['fetch', 'sensor']));
      expect(state.radioConfigs
          .firstWhere((c) => c.driverId == 'fetch')
          .address, '');
      expect(find.textContaining('SENSOR BUS added too'), findsOneWidget);
      checkErrors();
    });

    testWidgets('adding FETCH twice does not clone SENSOR BUS',
        (tester) async {
      final (state, checkErrors) = await pumpRadios(tester);
      await selectDriver(tester, 'FETCH (throwable sensor ball)');
      await tester.tap(find.text('Add radio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      while (tester.takeException() != null) {}
      // Add a second FETCH (a second ball): the bus must not clone.
      // The first add pushed the form below the fold — scroll the
      // button into view or the tap misses off-screen.
      await tester.ensureVisible(find.text('Add radio'));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('Add radio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      while (tester.takeException() != null) {}
      expect(state.radioConfigs.where((c) => c.driverId == 'sensor').length,
          1);
      expect(state.radioConfigs.where((c) => c.driverId == 'fetch').length,
          2);
      checkErrors();
    });

    testWidgets('SENSOR BUS and ESP32 also add with an empty address',
        (tester) async {
      final (state, checkErrors) = await pumpRadios(tester);
      await selectDriver(
          tester, 'SENSOR BUS (lidar / acoustic / PIR / …)');
      // The no-address hint shows, but the SENSOR BUS sentence does
      // not: it is FETCH-only.
      expect(find.textContaining('NO ADDRESS NEEDED'), findsOneWidget);
      expect(find.textContaining('ADDING FETCH ALSO ADDS SENSOR BUS'),
          findsNothing);
      await tester.tap(find.text('Add radio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      while (tester.takeException() != null) {}
      expect(state.radioConfigs.map((c) => c.driverId), contains('sensor'));
      checkErrors();
    });

    testWidgets('footer carries the standing tagline "Protect the herd"',
        (tester) async {
      final (_, checkErrors) = await pumpSettings(tester);
      // scrollUntilVisible defaults to find.byType(Scrollable), and
      // the Settings screen has more than one Scrollable — the main
      // ListView's is the outermost, i.e. the first in tree order.
      await tester.scrollUntilVisible(
        find.textContaining('PROTECT THE HERD'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      // Scrolling builds many more ListTiles, each tripping the
      // known pre-existing ink-splashes assertion — drain them like
      // the other tests do after a pump; checkErrors() below still
      // vets the captured set.
      while (tester.takeException() != null) {}
      expect(find.textContaining('PROTECT THE HERD'), findsOneWidget);
      expect(find.textContaining('FIRST OUT'), findsNothing);
      checkErrors();
    });

    testWidgets('SILVUS with an empty address is still rejected',
        (tester) async {
      final (state, checkErrors) = await pumpRadios(tester);
      await tester.tap(find.text('Add radio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      while (tester.takeException() != null) {}
      expect(state.radioConfigs, isEmpty);
      expect(find.text('Enter the radio address (IP)'), findsOneWidget);
      checkErrors();
    });
  });

  group('FetchScreen UNTRUSTED status', () {
    testWidgets('status card shows UNTRUSTED after LR20 events arrive',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      state.settings.simulatedMode = false;
      state.radioConfigs.add(RadioConfig(
          driverId: 'fetch', address: '', label: 'FETCH'));
      // Real-time waits do not advance inside testWidgets (fake
      // async): run the start + wait loop in runAsync so the radios
      // load and the Fetch poller actually appears.
      await tester.runAsync(() async {
        state.start();
        for (var i = 0; i < 20 && !state.hasFetchDriver; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(state.hasFetchDriver, isTrue);
      final driver = state.fetchDriver!;
      driver.datagramForTest(jsonEncode(_lr20Binary()));
      expect(driver.hasUntrustedEvents, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: FetchScreen(state: state)),
        ),
      );
      await tester.pump();
      expect(find.text('UNTRUSTED'), findsOneWidget);
      expect(find.textContaining('unauthenticated raw LoRa'), findsOneWidget);
      state.stop();
    });

    testWidgets('setup hint names the LR20 bridge and SENSOR BUS',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: FetchScreen(state: state)),
        ),
      );
      await tester.pump();
      expect(find.text('NO FETCH DRIVER'), findsOneWidget);
      expect(find.textContaining('lr20_bridge.py --port COM3'),
          findsOneWidget);
      expect(find.textContaining('SENSOR BUS'), findsOneWidget);
      expect(find.textContaining('Bench (no LoRa yet)'), findsNothing);
    });
  });

  group('FetchScreen SENSOR BUS row (review fix)', () {
    Future<FetchDriver> pumpWithBus(
        WidgetTester tester, {
      bool busConfigured = false,
      bool busEnabled = true,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final state = AppState();
      addTearDown(state.dispose);
      state.settings.simulatedMode = false;
      state.radioConfigs.add(RadioConfig(
          driverId: 'fetch', address: '', label: 'FETCH'));
      if (busConfigured) {
        state.radioConfigs.add(RadioConfig(
            driverId: 'sensor',
            address: '',
            label: 'SENSOR BUS',
            enabled: busEnabled));
      }
      await tester.runAsync(() async {
        state.start();
        for (var i = 0; i < 20 && !state.hasFetchDriver; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      expect(state.hasFetchDriver, isTrue);
      final driver = state.fetchDriver!;
      await tester.pumpWidget(
        MaterialApp(
          theme: buildDarkTheme(),
          home: Scaffold(body: FetchScreen(state: state)),
        ),
      );
      await tester.pump();
      addTearDown(state.stop);
      return driver;
    }

    testWidgets('configured-but-disabled bus reads DISABLED, not MISSING',
        (tester) async {
      await pumpWithBus(tester, busConfigured: true, busEnabled: false);
      expect(find.textContaining('disabled — enable SENSOR BUS'),
          findsOneWidget);
      expect(find.textContaining('MISSING'), findsNothing);
    });

    testWidgets('no bus configured at all still reads MISSING',
        (tester) async {
      await pumpWithBus(tester);
      expect(find.textContaining('MISSING — add SENSOR BUS'),
          findsOneWidget);
    });
  });
}
