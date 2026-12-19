import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:outride/services/device_autoconnect.dart';
import 'package:outride/services/home_discovery.dart';
import 'package:outride/services/radio_driver.dart';

void main() {
  group('parseGenericAnnounce', () {
    test('accepts a VOXL announce', () {
      final a = parseGenericAnnounce(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",'
        '"model":"Starling 2 Max","sdk":"1.8.1","t":1700000000}',
      );
      expect(a, isNotNull);
      expect(a!.kind, 'voxl');
      expect(a.sensorId, 'voxl2_starling');
      expect(a.displayName, 'Starling 2 Max');
    });

    test('accepts an unknown kind (future sensors announce the same way)',
        () {
      final a = parseGenericAnnounce(
        '{"type":"sensor_announce","kind":"lidar","sensor":"lidar1"}',
      );
      expect(a, isNotNull);
      expect(a!.kind, 'lidar');
      expect(a.displayName, 'lidar1');
    });

    test('drops malformed announces silently', () {
      expect(parseGenericAnnounce('not json'), isNull);
      expect(parseGenericAnnounce('{"type":"sensor_obs"}'), isNull);
      expect(
        parseGenericAnnounce(
            '{"type":"sensor_announce","sensor":"x"}'),
        isNull, // no kind
      );
      expect(
        parseGenericAnnounce(
            '{"type":"sensor_announce","kind":"voxl"}'),
        isNull, // no sensor id
      );
      expect(
        parseGenericAnnounce(
            '{"type":"sensor_announce","kind":"voxl","sensor":"  "}'),
        isNull, // blank sensor id
      );
      expect(parseGenericAnnounce('{"type":"sensor_announce"}'), isNull);
    });
  });

  group('isFetchBallTraffic', () {
    test('LR20 bridge BINARY observation is Fetch traffic', () {
      expect(
        isFetchBallTraffic(
          '{"type":"sensor_obs","obs":"BINARY","sensor":"lr20:fetch-ball",'
          '"triggered":true,"t":1700000000}',
        ),
        isTrue,
      );
    });

    test('bench FUSED event is Fetch traffic', () {
      expect(
        isFetchBallTraffic(
          '{"event":"FUSED","mag_g":1.02,"mic_trip":false,'
          '"mmwave_trip":true}',
        ),
        isTrue,
      );
    });

    test('bare FUSED event without Fetch fields is not Fetch traffic',
        () {
      // A bare {"event":"FUSED"} from any other sender must not
      // auto-add a ball (S5): the FUSED branch needs a Fetch-shaped
      // field.
      expect(isFetchBallTraffic('{"event":"FUSED"}'), isFalse);
      expect(
        isFetchBallTraffic('{"event":"FUSED","other":1}'),
        isFalse,
      );
    });

    test('other traffic is not Fetch traffic', () {
      expect(
        isFetchBallTraffic(
          '{"type":"sensor_obs","obs":"BINARY","sensor":"pir1",'
          '"triggered":true}',
        ),
        isFalse,
      );
      expect(
        isFetchBallTraffic(
          '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2"}',
        ),
        isFalse,
      );
      expect(isFetchBallTraffic('garbage'), isFalse);
      expect(isFetchBallTraffic(''), isFalse);
    });
  });

  group('KnownDeviceStore', () {
    test('round-trips and dedupes by key (last wins)', () {
      const a = KnownDevice(
        familyId: 'silvus',
        address: '172.17.97.182',
        label: 'SILVUS USB',
        role: 'RF TRIPWIRE',
        transport: 'USB',
        port: 'USB · 172.17.97.182',
        lastSeenMs: 1700000000000,
      );
      const b = KnownDevice(
        familyId: 'silvus',
        address: '172.17.97.182',
        label: 'SILVUS USB (RENAMED)',
        role: 'RF TRIPWIRE',
        transport: 'USB',
      );
      const c = KnownDevice(
        familyId: 'voxl',
        address: 'voxl2_starling',
        label: 'VOXL2_STARLING',
        role: 'PERCEPTION (DETECT + VIO)',
        transport: 'UDP ANNOUNCE',
        port: 'UDP 49160',
      );
      final raw = KnownDeviceStore.encode([a, b, c]);
      final back = KnownDeviceStore.decode(raw)!;
      expect(back.length, 2);
      expect(back.firstWhere((d) => d.key == 'silvus@172.17.97.182').label,
          'SILVUS USB (RENAMED)');
      expect(
        back.firstWhere((d) => d.key == 'voxl@voxl2_starling').port,
        'UDP 49160',
      );
    });

    test('corrupt entries are skipped, garbage returns null', () {
      expect(KnownDeviceStore.decode(null), isNull);
      expect(KnownDeviceStore.decode('not json'), isNull);
      expect(KnownDeviceStore.decode('{"a":1}'), isNull);
      final raw = jsonEncode([
        {
          'familyId': 'voxl',
          'address': 'voxl2',
          'label': 'VOXL2',
          'role': 'PERCEPTION (DETECT + VIO)',
          'transport': 'UDP ANNOUNCE',
        },
        {'familyId': '', 'address': ''}, // corrupt: skipped
        'not a map', // corrupt: skipped
      ]);
      final back = KnownDeviceStore.decode(raw)!;
      expect(back.length, 1);
      expect(back.single.key, 'voxl@voxl2');
    });
  });

  group('portLabelForConfig', () {
    test('real values only, per driver', () {
      expect(
        portLabelForConfig(
            RadioConfig(driverId: 'silvus', address: '172.17.97.182')),
        'USB · 172.17.97.182',
      );
      expect(
        portLabelForConfig(
            RadioConfig(driverId: 'silvus', address: '192.168.1.50')),
        'LAN 192.168.1.50:80',
      );
      expect(
        portLabelForConfig(
            RadioConfig(driverId: 'meshtastic', address: '192.168.1.51')),
        'TCP 4403 · 192.168.1.51',
      );
      expect(
        portLabelForConfig(RadioConfig(driverId: 'sensor', address: '')),
        'UDP 49160',
      );
      expect(
        portLabelForConfig(RadioConfig(driverId: 'esp32', address: '')),
        'UDP 49160',
      );
      expect(
        portLabelForConfig(RadioConfig(driverId: 'fetch', address: '')),
        'UDP 49160',
      );
      expect(
        portLabelForConfig(
            RadioConfig(driverId: 'sdr', address: '127.0.0.1:49161')),
        '127.0.0.1:49161',
      );
      expect(
        portLabelForConfig(RadioConfig(driverId: 'sim', address: '')),
        'SIMULATED',
      );
    });
  });

  group('HomeDiscovery aggregation', () {
    late HomeDiscovery discovery;
    late List<AutoConnectCandidate> candidates;
    late List<GenericAnnounce> announces;
    late int fetchTraffic;
    late String? savedKnown;
    late DateTime now;

    /// Every instance built here is disposed exactly once by the
    /// group tearDown (rebuilding mid-test must NOT dispose the
    /// old instance by hand — ChangeNotifier.dispose is once-only).
    final created = <HomeDiscovery>[];

    HomeDiscovery build({
      List<DeviceWatcher> watchers = const [],
      Future<String?> Function()? loadKnown,
    }) {
      final d = HomeDiscovery(
        watchers: watchers,
        onCandidate: (c) async => candidates.add(c),
        onAnnounce: (a) async => announces.add(a),
        onFetchTraffic: () async => fetchTraffic++,
        ensureListening: (_) async {},
        releaseListening: (_) {},
        loadKnown: loadKnown,
        saveKnown: (raw) async => savedKnown = raw,
        now: () => now,
      );
      created.add(d);
      return d;
    }

    setUp(() {
      candidates = [];
      announces = [];
      fetchTraffic = 0;
      savedKnown = null;
      now = DateTime.utc(2026, 12, 9, 12, 0, 0);
      discovery = build();
      addTearDown(() {
        for (final d in created) {
          d.dispose();
        }
        created.clear();
      });
    });

    test('VOXL announce lists the node as connected', () async {
      await discovery.start();
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",'
        '"model":"Starling 2 Max","sdk":"1.8.1"}',
      );
      expect(announces.length, 1);
      expect(announces.single.kind, 'voxl');
      final rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.displayName, 'STARLING 2 MAX');
      expect(rows.single.status, HomeDeviceStatus.connected);
      expect(rows.single.port, 'UDP 49160');
      expect(rows.single.role, 'PERCEPTION (DETECT + VIO)');
      // Remembered: the known store got the node.
      expect(savedKnown, isNotNull);
      expect(KnownDeviceStore.decode(savedKnown)!.single.key,
          'voxl@voxl2_starling');
    });

    test('Fetch bridge traffic lists the ball and fires the callback',
        () async {
      await discovery.start();
      discovery.datagramForTest(
        '{"type":"sensor_obs","obs":"BINARY","sensor":"lr20:fetch-ball",'
        '"triggered":true,"t":1700000000}',
      );
      expect(fetchTraffic, 1);
      final rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.familyId, 'fetch');
      expect(rows.single.status, HomeDeviceStatus.connected);
      expect(rows.single.port, 'UDP 49160');
      // A second datagram (bench FUSED form) refreshes, not duplicates.
      discovery.datagramForTest('{"event":"FUSED","mag_g":1.0}');
      expect(fetchTraffic, 2);
      expect(discovery.devices.length, 1);
    });

    test('malformed datagrams are dropped silently', () async {
      await discovery.start();
      discovery.datagramForTest('garbage');
      discovery.datagramForTest('{"type":"sensor_obs","obs":"RANGE"}');
      discovery.datagramForTest(
          '{"type":"sensor_announce","kind":"voxl"}');
      expect(discovery.devices, isEmpty);
      expect(announces, isEmpty);
      expect(fetchTraffic, 0);
    });

    test('remembered device: FINDING, then CONNECTED on announce, '
        'then UNAVAILABLE when stale — never deleted', () async {
      final stored = KnownDeviceStore.encode([
        const KnownDevice(
          familyId: 'voxl',
          address: 'voxl2_starling',
          label: 'VOXL2_STARLING',
          role: 'PERCEPTION (DETECT + VIO)',
          transport: 'UDP ANNOUNCE',
          port: 'UDP 49160',
        ),
      ]);
      discovery = build(loadKnown: () async => stored);
      await discovery.start();
      var rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.discovering);
      expect(rows.single.reason, contains('Saved'));

      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling"}',
      );
      expect(discovery.devices.single.status, HomeDeviceStatus.connected);

      // 91 s of silence: three missed 30 s announce beats.
      now = now.add(const Duration(seconds: 91));
      discovery.tickStalenessForTest(now);
      rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.unavailable);
      expect(rows.single.reason, contains('still saved'));

      // Hearing it again revives the same row.
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling"}',
      );
      expect(discovery.devices.single.status, HomeDeviceStatus.connected);
    });

    test('remembered device never heard demotes to UNAVAILABLE on the '
        'first staleness sweep', () async {
      final stored = KnownDeviceStore.encode([
        const KnownDevice(
          familyId: 'voxl',
          address: 'voxl2_starling',
          label: 'VOXL2_STARLING',
          role: 'PERCEPTION (DETECT + VIO)',
          transport: 'UDP ANNOUNCE',
          port: 'UDP 49160',
        ),
      ]);
      discovery = build(loadKnown: () async => stored);
      await discovery.start();
      expect(discovery.devices.single.status, HomeDeviceStatus.discovering);

      // One sweep, no announce, no watcher claim: demoted, not deleted.
      discovery.tickStalenessForTest(now);
      var rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.unavailable);
      expect(rows.single.reason, contains('not heard this launch'));

      // Hearing it later still revives the same row.
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling"}',
      );
      expect(discovery.devices.single.status, HomeDeviceStatus.connected);
    });

    test('remembered lastSeen persists only after it moves 10 s',
        () async {
      await discovery.start();
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2"}',
      );
      var stored = KnownDeviceStore.decode(savedKnown)!;
      final firstSeen =
          DateTime.utc(2026, 12, 9, 12).millisecondsSinceEpoch;
      expect(stored.single.lastSeenMs, firstSeen);

      // 2 s later: same announce, timestamp-only change — no rewrite.
      now = now.add(const Duration(seconds: 2));
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2"}',
      );
      stored = KnownDeviceStore.decode(savedKnown)!;
      expect(stored.single.lastSeenMs, firstSeen);

      // 11 s after that: lastSeen moved past the gap — rewritten.
      now = now.add(const Duration(seconds: 11));
      discovery.datagramForTest(
        '{"type":"sensor_announce","kind":"voxl","sensor":"voxl2"}',
      );
      stored = KnownDeviceStore.decode(savedKnown)!;
      expect(stored.single.lastSeenMs, now.millisecondsSinceEpoch);
    });

    test('dispose during bind releases the listener, no callbacks after',
        () async {
      final bind = Completer<void>();
      final load = Completer<String?>();
      var released = false;
      final d = HomeDiscovery(
        watchers: const [],
        onCandidate: (_) async {},
        onAnnounce: (_) async {},
        onFetchTraffic: () async {},
        ensureListening: (_) => bind.future,
        releaseListening: (_) {
          released = true;
        },
        loadKnown: () => load.future,
        now: () => now,
      );
      addTearDown(d.dispose);
      final starting = d.start();
      // Let the store load finish so start() reaches the bind…
      load.complete(null);
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      // …then dispose lands while the bind is still in flight.
      d.dispose();
      bind.complete();
      await starting;
      expect(released, isTrue);
    });

    test('watcher candidate + announce + remembered merge to one row',
        () async {
      final watcher = SilvusUsbWatcher(
        listInterfaceAddresses: () async => ['172.17.97.10'],
        validate: (_) async => true,
      );
      discovery = build(watchers: [watcher]);
      await discovery.start();
      await discovery.pollWatchersForTest();
      expect(candidates.length, 1);
      expect(candidates.single.address, '172.17.97.182');
      var rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.connecting);
      expect(rows.single.port, 'USB · 172.17.97.182');

      // A second poll re-reports while no config exists yet (the
      // AppState handler dedupes the add — same as the old
      // coordinator, whose isKnown only checks configs).
      await discovery.pollWatchersForTest();
      expect(candidates.length, 2);
      expect(discovery.devices.length, 1);

      // Once the config lands, the row becomes a config row and
      // the watcher goes quiet.
      discovery.syncConfigs(
        [RadioConfig(driverId: 'silvus', address: '172.17.97.182')],
        polling: false,
        statusByKey: const {},
      );
      rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.source, HomeDeviceSource.config);
      expect(rows.single.status, HomeDeviceStatus.discovering);
      expect(rows.single.reason, contains('Start'));
      await discovery.pollWatchersForTest();
      expect(candidates.length, 2);
    });

    test('watcher does not swallow a remembered-but-unconfigured device',
        () async {
      // Regression: isKnown must check configs only. A remembered
      // Silvus with no config must still be reported so it can be
      // auto-added.
      final stored = KnownDeviceStore.encode([
        const KnownDevice(
          familyId: 'silvus',
          address: '172.17.97.182',
          label: 'SILVUS USB (AUTO)',
          role: 'RF TRIPWIRE',
          transport: 'USB',
          port: 'USB · 172.17.97.182',
        ),
      ]);
      final watcher = SilvusUsbWatcher(
        listInterfaceAddresses: () async => ['172.17.97.10'],
        validate: (_) async => true,
      );
      discovery =
          build(watchers: [watcher], loadKnown: () async => stored);
      await discovery.start();
      expect(discovery.devices.single.status, HomeDeviceStatus.discovering);
      await discovery.pollWatchersForTest();
      expect(candidates.length, 1);
    });
  });

  group('HomeDiscovery syncConfigs status transitions', () {
    late HomeDiscovery discovery;

    setUp(() {
      discovery = HomeDiscovery(
        watchers: const [],
        onCandidate: (_) async {},
        onAnnounce: (_) async {},
        onFetchTraffic: () async {},
        ensureListening: (_) async {},
        releaseListening: (_) {},
        now: () => DateTime.utc(2026, 12, 9, 12),
      );
      addTearDown(discovery.dispose);
    });

    HomeDevice row(String key) => discovery.devices
        .singleWhere((d) => d.key == key);

    test('disabled → NEEDS A TAP; idle → FINDING; live → CONNECTED; '
        'error → UNAVAILABLE', () {
      final configs = [
        RadioConfig(driverId: 'silvus', address: '172.17.97.182'),
        RadioConfig(
            driverId: 'meshtastic', address: '192.168.1.51', enabled: false),
      ];
      discovery.syncConfigs(configs, polling: false, statusByKey: const {});
      expect(row('meshtastic@192.168.1.51').status,
          HomeDeviceStatus.needsOneTap);
      expect(row('meshtastic@192.168.1.51').tapAction,
          HomeTapAction.enableRadio);
      expect(row('silvus@172.17.97.182').status,
          HomeDeviceStatus.discovering);
      expect(row('silvus@172.17.97.182').port, 'USB · 172.17.97.182');

      discovery.syncConfigs(configs,
          polling: true,
          statusByKey: {
            'silvus@172.17.97.182': DriverStatus(
              driverId: 'silvus',
              label: 'SILVUS',
              enabled: true,
              lastPoll: DateTime.utc(2026, 12, 9, 12),
            ),
          });
      expect(row('silvus@172.17.97.182').status,
          HomeDeviceStatus.connected);

      discovery.syncConfigs(configs,
          polling: true,
          statusByKey: {
            'silvus@172.17.97.182': DriverStatus(
              driverId: 'silvus',
              label: 'SILVUS',
              enabled: true,
              lastPoll: DateTime.utc(2026, 12, 9, 12),
              error: 'Poll error: connection refused',
            ),
          });
      expect(row('silvus@172.17.97.182').status,
          HomeDeviceStatus.unavailable);
      expect(row('silvus@172.17.97.182').reason,
          contains("Can't connect: it refused the connection"));
    });

    test('two FETCH balls sync as two rows, each with its own config '
        'index', () {
      discovery.syncConfigs(
        [
          RadioConfig(driverId: 'fetch', address: ''),
          RadioConfig(driverId: 'fetch', address: ''),
        ],
        polling: false,
        statusByKey: const {},
      );
      final fetchRows =
          discovery.devices.where((d) => d.familyId == 'fetch').toList();
      expect(fetchRows.length, 2);
      expect(
        fetchRows.map((d) => d.key).toSet(),
        {'fetch@ball-1', 'fetch@ball-2'},
      );
      expect(
        fetchRows.map((d) => d.configIndex).toSet(),
        {0, 1},
      );
    });

    test('removing a config keeps a remembered NEEDS A TAP row', () {
      discovery.syncConfigs(
        [RadioConfig(driverId: 'silvus', address: '172.17.97.182')],
        polling: false,
        statusByKey: const {},
      );
      expect(discovery.devices.length, 1);
      discovery.syncConfigs([], polling: false, statusByKey: const {});
      final rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.needsOneTap);
      expect(rows.single.reason, contains('Removed'));
      expect(rows.single.tapAction, HomeTapAction.addRadio);
    });

    test('LAN scan hits are NEEDS A TAP, never auto-added', () {
      discovery.noteScanResult(
        familyId: 'meshtastic',
        address: '192.168.1.51',
        label: '192.168.1.51',
      );
      final rows = discovery.devices;
      expect(rows.length, 1);
      expect(rows.single.status, HomeDeviceStatus.needsOneTap);
      expect(rows.single.port, 'TCP 4403 · 192.168.1.51');
      expect(rows.single.tapAction, HomeTapAction.addRadio);
      // A second note of the same hit does not duplicate.
      discovery.noteScanResult(
        familyId: 'meshtastic',
        address: '192.168.1.51',
        label: '192.168.1.51',
      );
      expect(discovery.devices.length, 1);
    });
  });
}
