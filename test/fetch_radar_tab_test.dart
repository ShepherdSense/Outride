/// Fetch bottom tab + radar scope (Jeremy, Dec 15, 2026): the tab
/// exists only while a ball is reporting; radar dots encode sensor
/// channel, never a faked direction/range; "possible person" max.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/main.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/utils/shell_layout.dart';

FetchEvent ev(DateTime at,
        {bool mmwave = false,
        bool mic = false,
        double? rangeM,
        double? bleRssi,
        bool ble = false,
        String ballId = 'fetch',
        bool fix = false,
        double? lat,
        double? lon,
        bool meshed = false}) =>
    FetchEvent(
      receivedAt: at,
      mmwaveTrip: mmwave,
      micTrip: mic,
      bleTrip: ble,
      mmwaveRangeM: rangeM,
      bleRssi: bleRssi,
      ballId: ballId,
      gpsFix: fix,
      lat: lat,
      lon: lon,
      meshed: meshed,
    );

void main() {
  final now = DateTime.now();

  group('bottom destinations', () {
    test('no Fetch tab without a connected ball', () {
      expect(outrideDestinations(fetchConnected: false),
          isNot(contains(OutrideDest.fetch)));
    });
    test('Fetch tab appears between Sensors and Settings', () {
      final d = outrideDestinations(fetchConnected: true);
      expect(d.indexOf(OutrideDest.fetch),
          d.indexOf(OutrideDest.sensors) + 1);
      expect(d.indexOf(OutrideDest.settings),
          d.indexOf(OutrideDest.fetch) + 1);
    });
  });

  group('Windows hub vs Android EUD shell', () {
    test('wide Windows = rail multi-panel', () {
      expect(
          outrideShellFor(width: 1400, platform: TargetPlatform.windows),
          OutrideShell.rail);
      expect(outrideWidePanels(width: 1400, platform: TargetPlatform.windows),
          isTrue);
    });
    test('Android stays touch-first bottom nav even when wide', () {
      expect(
          outrideShellFor(width: 1400, platform: TargetPlatform.android),
          OutrideShell.bottomNav);
    });
    test('narrow Windows window falls back to bottom nav', () {
      expect(outrideShellFor(width: 600, platform: TargetPlatform.windows),
          OutrideShell.bottomNav);
    });
  });

  group('driver connected window', () {
    test('configured-but-silent driver is not connected', () {
      expect(FetchDriver().isConnectedAt(now), isFalse);
    });
    test('recent arrival connects; 91 s quiet disconnects', () {
      final d = FetchDriver();
      d.ingestForTest(ev(now));
      final arrival = d.lastHeardAt!;
      expect(
          d.isConnectedAt(arrival.add(const Duration(seconds: 89))), isTrue);
      expect(
          d.isConnectedAt(arrival.add(const Duration(seconds: 91))), isFalse);
    });
    test('bridge clock skewed ahead still connects on arrival', () {
      final d = FetchDriver();
      d.ingestForTest(ev(now.add(const Duration(minutes: 5))));
      expect(d.isConnectedAt(DateTime.now()), isTrue);
    });
  });

  group('radar blips', () {
    test('mmWave reads possible person, never identity', () {
      final blips = fetchRadarBlips([ev(now, mmwave: true)], now);
      expect(blips.single.label, contains('POSSIBLE PERSON'));
      expect(blips.single.label, isNot(contains('ENEMY')));
    });
    test('latest trip per channel only; stale and future dropped', () {
      final blips = fetchRadarBlips([
        ev(now.subtract(const Duration(seconds: 10)), mic: true),
        ev(now.subtract(const Duration(seconds: 60)), mic: true),
        ev(now.subtract(const Duration(minutes: 3)), mmwave: true),
      ], now);
      expect(blips.length, 1);
      expect(blips.single.sensor, FetchTripSensor.mic);
      expect(blips.single.age.inSeconds, 10);
    });
    test('quiet ball = no dots (not a clear claim)', () {
      expect(fetchRadarBlips([ev(now)], now), isEmpty);
    });
  });

  group('estimated distance per dot', () {
    test('mmWave UART range gate is a real estimate', () {
      final b = fetchRadarBlips([ev(now, mmwave: true, rangeM: 3.5)], now)
          .single;
      expect(b.estDistanceM, 3.5);
      expect(b.estLabel, 'EST 3.5 M');
      expect(b.estSource, contains('range gate'));
      expect(b.radiusFrac, closeTo(3.5 / 15, 0.01)); // 15 m scope, rings 2/5/10/15
    });
    test('mmWave OT1 only: zone bound, never a fake point distance', () {
      final b = fetchRadarBlips([ev(now, mmwave: true)], now).single;
      expect(b.estDistanceM, isNull);
      expect(b.estLabel, 'EST ≤8 M');
      expect(b.estSource, contains('presence zone'));
    });
    test('BLE RSSI path-loss estimate, labelled rough', () {
      final b = fetchRadarBlips([ev(now, ble: true, bleRssi: -84)], now)
          .single;
      // (-59+84)/25 = 1 -> 10 m
      expect(b.estDistanceM, closeTo(10, 0.5));
      expect(b.estSource, contains('rough'));
    });
    test('mic loudness never becomes a distance', () {
      final b = fetchRadarBlips([ev(now, mic: true)], now).single;
      expect(b.estDistanceM, isNull);
      expect(b.estLabel, 'EST RANGE UNKNOWN');
    });
    test('wire range/RSSI parse, garbage fields dropped', () {
      final e = FetchEvent.tryParseJson({
        'event': 'FUSED',
        'mmwave_trip': true,
        'mmwave_range_m': 2.8,
        'ble_rssi': -70,
        'wifi_rssi': 999,
      })!;
      expect(e.mmwaveRangeM, 2.8);
      expect(e.bleRssi, -70);
      expect(e.wifiRssi, isNull);
    });
  });

  group('multi-ball honesty', () {
    test('blips filter to the plotted ball', () {
      final blips = fetchRadarBlips(
        [ev(now, mmwave: true, ballId: 'ball2'), ev(now, mic: true)],
        now,
        ballId: 'fetch',
      );
      expect(blips.single.sensor, FetchTripSensor.mic);
    });
    test('coincident balls: bearing unknown, not fake north', () {
      final d = FetchDriver();
      d.ingestForTest(ev(now, fix: true, lat: 35.0, lon: -79.0));
      d.ingestForTest(
          ev(now, ballId: 'ball2', fix: true, lat: 35.0, lon: -79.0));
      expect(fetchRadarBalls(d, now).single.bearingDeg, isNull);
    });
  });

  group('other balls on scope', () {
    test('green dot only with fixes both ends, real bearing', () {
      final d = FetchDriver();
      // Primary at origin-ish, second ball ~2.2 km north, meshed.
      d.ingestForTest(ev(now, fix: true, lat: 35.0, lon: -79.0));
      d.ingestForTest(ev(now,
          ballId: 'ball2', fix: true, lat: 35.02, lon: -79.0, meshed: true));
      final balls = fetchRadarBalls(d, now);
      expect(balls.single.id, 'ball2');
      expect(balls.single.bearingDeg, closeTo(0, 1));
      expect(balls.single.distanceM, closeTo(2224, 60));
      expect(balls.single.meshed, isTrue);
    });
    test('no fix on other ball = no dot, never guessed', () {
      final d = FetchDriver();
      d.ingestForTest(ev(now, fix: true, lat: 35.0, lon: -79.0));
      d.ingestForTest(ev(now, ballId: 'ball2'));
      expect(fetchRadarBalls(d, now), isEmpty);
    });
    test('no fix on primary = no green dots at all', () {
      final d = FetchDriver();
      d.ingestForTest(ev(now));
      d.ingestForTest(
          ev(now, ballId: 'ball2', fix: true, lat: 35.02, lon: -79.0));
      expect(fetchRadarBalls(d, now), isEmpty);
    });
  });
}
