import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/services/device_autoconnect.dart';
import 'package:outride/services/home_discovery.dart';
import 'package:outride/services/radio_driver.dart';
import 'package:outride/state/app_state.dart';

/// Flush the unawaited home-discovery callbacks (announce/fetch
/// handlers run off the hub listener, not the caller's await).
Future<void> _flush() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
    });
  });

  group('AppState.addFetchBall', () {
    test('adds FETCH + SENSOR BUS, second add is a second ball, '
        'bus never clones', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();

      final first = await state.addFetchBall();
      expect(first.fetchAdded, isTrue);
      expect(first.sensorAdded, isTrue);
      expect(
        state.radioConfigs.where((c) => c.driverId == 'fetch').length,
        1,
      );
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );

      // A second ball: FETCH 2, SENSOR BUS still 1 — the LR20
      // branch's tested semantics.
      final second = await state.addFetchBall();
      expect(second.fetchAdded, isTrue);
      expect(second.sensorAdded, isFalse);
      expect(
        state.radioConfigs.where((c) => c.driverId == 'fetch').length,
        2,
      );
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );
    });

    test('does not re-add a disabled SENSOR BUS', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();

      // Operator explicitly disabled the bus earlier.
      await state.addRadio(
        RadioConfig(driverId: 'sensor', address: '', enabled: false),
      );
      final added = await state.addFetchBall();
      expect(added.fetchAdded, isTrue);
      expect(added.sensorAdded, isFalse);
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );
      expect(
        state.radioConfigs
            .singleWhere((c) => c.driverId == 'sensor')
            .enabled,
        isFalse,
      );
    });
  });

  group('Boot watcher switch (B1)', () {
    test('Silvus-USB auto-connect OFF at boot: watcher candidate adds '
        'nothing', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode(
            {'simulatedMode': false, 'autoConnectSilvusUsb': false}),
      });
      final reported = <AutoConnectCandidate>[];
      final watcher = SilvusUsbWatcher(
        listInterfaceAddresses: () async => ['172.17.97.10'],
        validate: (_) async => true,
      );
      final discovery = HomeDiscovery(
        watchers: [watcher],
        onCandidate: (c) async => reported.add(c),
        onAnnounce: (_) async {},
        onFetchTraffic: () async {},
        ensureListening: (_) async {},
        releaseListening: (_) {},
      );
      final state = AppState(homeDiscoveryOverride: discovery);
      addTearDown(state.dispose);
      // Let the persisted settings load land.
      await _flush();
      expect(state.homeDiscovery.watchersEnabled, isFalse);
      state.startHomeDiscovery();
      await _flush();
      await state.homeDiscovery.pollWatchersForTest();
      expect(reported, isEmpty);
      expect(state.radioConfigs, isEmpty);
    });
  });

  group('Two FETCH balls (B2)', () {
    test('two balls are two home rows, each with its own config index '
        'and ENABLE tap', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();

      await state.addFetchBall();
      await state.addFetchBall();
      final fetchRows =
          state.homeDevices.where((d) => d.familyId == 'fetch').toList();
      expect(fetchRows.length, 2);
      expect(
        fetchRows.map((d) => d.key).toSet(),
        {'fetch@ball-1', 'fetch@ball-2'},
      );
      // radioConfigs is [fetch, sensor, fetch]: ball 1 is index 0,
      // ball 2 is index 2 — not 0 and 1.
      expect(
        fetchRows.map((d) => d.configIndex).toSet(),
        {0, 2},
      );

      // Disable both balls, then ENABLE ball 1: only ball 1 comes back.
      await state.setRadioEnabled(0, false);
      await state.setRadioEnabled(2, false);
      final ball1 = state.homeDevices.singleWhere(
        (d) => d.key == 'fetch@ball-1',
      );
      expect(ball1.tapAction, HomeTapAction.enableRadio);
      expect(ball1.configIndex, 0);
      await state.handleHomeTap(ball1);
      expect(state.radioConfigs[0].enabled, isTrue);
      expect(state.radioConfigs[2].enabled, isFalse);
    });
  });

  group('Web sim store-only start (S1)', () {
    test('remembered rows load on web, with no listener', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
        'rf_sentry_known_devices_v1': KnownDeviceStore.encode([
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
      final state = AppState(isWebOverride: true);
      addTearDown(state.dispose);
      state.startHomeDiscovery();
      var found = false;
      for (var i = 0; i < 50 && !found; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        found = state.homeDevices.any((d) => d.key == 'voxl@voxl2_starling');
      }
      expect(found, isTrue);
      final row = state.homeDevices.singleWhere(
        (d) => d.key == 'voxl@voxl2_starling',
      );
      expect(row.status, HomeDeviceStatus.discovering);
      expect(row.port, 'UDP 49160');
    });
  });

  group('Transport port labels (S6a)', () {
    test('WireGuard row without an address reads WIREGUARD, not the '
        'pool subnet', () async {
      final state = AppState(
        wireguardProbe: () async => false,
        wireguardAddressProbe: () async => null,
      );
      addTearDown(state.dispose);
      await _flush();
      final row = state.homeTransportDevices.singleWhere(
        (d) => d.familyId == 'wireguard',
      );
      expect(row.port, 'WIREGUARD');
    });
  });

  group('Home discovery → AppState (simulated end-to-end)', () {
    test('Fetch bridge traffic auto-adds FETCH + SENSOR BUS', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();
      expect(
        state.radioConfigs.where((c) => c.driverId == 'fetch'),
        isEmpty,
      );

      state.homeDiscovery.datagramForTest(
        '{"type":"sensor_obs","obs":"BINARY","sensor":"lr20:fetch-ball",'
        '"triggered":true,"t":1700000000}',
      );
      await _flush();
      expect(
        state.radioConfigs.where((c) => c.driverId == 'fetch').length,
        1,
      );
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );
      final fetchRow = state.homeDevices.singleWhere(
        (d) => d.familyId == 'fetch',
      );
      expect(fetchRow.port, 'UDP 49160');
      expect(fetchRow.status, HomeDeviceStatus.discovering);
    });

    test('VOXL announce auto-adds SENSOR BUS (ingest path)', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor'),
        isEmpty,
      );

      state.homeDiscovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",'
        '"model":"Starling 2 Max"}',
      );
      await _flush();
      expect(
        state.radioConfigs.where((c) => c.driverId == 'sensor').length,
        1,
      );
      final voxlRow = state.homeDevices.singleWhere(
        (d) => d.familyId == 'voxl',
      );
      expect(voxlRow.status, HomeDeviceStatus.connected);
      expect(voxlRow.port, 'UDP 49160');
    });

    test('malformed announces change nothing', () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();
      state.homeDiscovery.datagramForTest('garbage');
      state.homeDiscovery.datagramForTest(
          '{"type":"sensor_announce","kind":"voxl"}');
      await _flush();
      // The standing cooperative-feed rows are always present
      // (NEEDS A TAP); malformed announces add nothing beyond them.
      expect(state.homeDevices.map((d) => d.familyId),
          ['aryaos', 'sparrow', 'airspace', 'remoteid-sentinel', 'ados',
            'mayara']);
      expect(state.radioConfigs, isEmpty);
    });

    test('Start begins the fused picture and lists the sim mesh',
        () async {
      final state = AppState();
      addTearDown(state.dispose);
      await _flush();
      expect(state.polling, isFalse);

      state.start();
      await _flush();
      expect(state.polling, isTrue);
      expect(state.connectionLabel, isNot('Idle — press Start'));
      // The sim row lands as CONNECTING on the first sync (no poll
      // yet) and flips CONNECTED on the 1 s watchdog sync, once the
      // first poll lands.
      HomeDevice? simRow;
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final matches = state.homeDevices
            .where((d) => d.familyId == 'sim')
            .toList();
        if (matches.isNotEmpty &&
            matches.single.status == HomeDeviceStatus.connected) {
          simRow = matches.single;
          break;
        }
      }
      expect(simRow, isNotNull);
      expect(simRow!.port, 'SIMULATED');

      state.stop();
      expect(state.polling, isFalse);
      // The ad-hoc sim mesh vanishes on Stop — it only exists
      // while it runs, and is never remembered as a device.
      expect(state.homeDevices.where((d) => d.familyId == 'sim'), isEmpty);
    });

    test('remembered devices load from the known store', () async {
      SharedPreferences.setMockInitialValues({
        'rf_sentry_zmeta_v1': jsonEncode({'simulatedMode': true}),
        'rf_sentry_known_devices_v1': KnownDeviceStore.encode([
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
      final state = AppState();
      addTearDown(state.dispose);
      // Discovery starts from the app shell in production, not the
      // constructor — start it explicitly here; it is what loads
      // the known store.
      state.startHomeDiscovery();
      // The store loads async off start(); wait for it.
      var found = false;
      for (var i = 0; i < 50 && !found; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        found = state.homeDevices.any((d) => d.key == 'voxl@voxl2_starling');
      }
      expect(found, isTrue);
      final row =
          state.homeDevices.singleWhere((d) => d.key == 'voxl@voxl2_starling');
      expect(row.status, HomeDeviceStatus.discovering);
      expect(row.port, 'UDP 49160');
    });
  });
}
