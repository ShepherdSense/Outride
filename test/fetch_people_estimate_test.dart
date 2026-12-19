/// Fetch honest people-count estimate + multi-dot radar
/// (Jeremy, Dec 16, 2026): three distinct detections speak as
/// "three possible people" and draw three dots — but a single
/// mmWave OT1 pin never becomes a number, radios alone stay
/// "devices", and every count carries confidence + source.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_people_estimate.dart';
import 'package:outride/services/fetch_voice_alerts.dart';

final _now = DateTime(2026, 12, 16, 12, 0, 0);

FetchTransmitter _tx(String id, {double? rssi, bool wifi = false}) =>
    FetchTransmitter(
      channel: wifi ? FetchTripSensor.wifi : FetchTripSensor.ble,
      key: FetchEvent.hashTransmitterId(id),
      rssi: rssi,
    );

FetchEvent _ev(
  DateTime at, {
  bool accel = false,
  bool mic = false,
  bool mmwave = false,
  bool ble = false,
  bool wifi = false,
  List<FetchTransmitter> bleTx = const [],
  List<FetchTransmitter> wifiTx = const [],
  int? bleNew,
  int? wifiNew,
  int? bleNearby,
  int? wifiBeacons,
  String ballId = 'fetch',
  bool gpsFix = false,
  double? lat,
  double? lon,
}) =>
    FetchEvent(
      receivedAt: at,
      accelTrip: accel,
      micTrip: mic,
      mmwaveTrip: mmwave,
      bleTrip: ble || bleTx.isNotEmpty,
      wifiTrip: wifi || wifiTx.isNotEmpty,
      bleTransmitters: bleTx,
      wifiTransmitters: wifiTx,
      bleNewCount: bleNew,
      wifiNewCount: wifiNew,
      bleNearby: bleNearby,
      wifiBeacons: wifiBeacons,
      ballId: ballId,
      gpsFix: gpsFix,
      lat: lat,
      lon: lon,
    );

void main() {
  group('wire parsing: distinct transmitters', () {
    test('FUSED list + count parse; raw address never retained', () {
      final e = FetchEvent.tryParseJson({
        'event': 'FUSED',
        'ble_trip': true,
        'wifi_trip': true,
        'ble_transmitters': [
          {'mac': 'AA:BB:CC:DD:EE:01', 'rssi': -71},
          {'id': 'watch-7', 'rssi': -80},
          'earbuds-2',
          {'mac': 'AA:BB:CC:DD:EE:01', 'rssi': -70}, // dupe id
          {'id': 'known-router', 'known': true},
          42.5, // garbage-ish numeric id still hashes, harmless
          {'rssi': 'loud'}, // no id, bad rssi -> anonymous, rssi dropped
        ],
        'wifi_transmitters': [
          {'bssid': '11:22:33:44:55:66', 'rssi': -65},
        ],
        'ble_new': 3,
        'wifi_new_count': 1,
      })!;
      expect(e.bleTransmitters.length, 6);
      expect(
        e.bleTransmitters.map((t) => t.key),
        isNot(contains('aa:bb:cc:dd:ee:01')),
      );
      expect(e.bleTransmitters.first.key, hasLength(8));
      expect(e.bleTransmitters.first.rssi, -71);
      expect(e.bleTransmitters.where((t) => !t.tripped).length, 1);
      expect(e.wifiTransmitters.single.rssi, -65);
      expect(e.bleNewCount, 3);
      expect(e.wifiNewCount, 1);
    });

    test('BINARY (LR20) path parses the same fields', () {
      final e = FetchEvent.tryParseBinaryJson({
        'type': 'sensor_obs',
        'obs': 'BINARY',
        'sensor': 'lr20:fetch-ball',
        'triggered': true,
        'ble_trip': true,
        'mmwave_trip': true,
        'ble_new': 3,
        'ble_transmitters': [
          {'id': 'a', 'rssi': -60},
          {'id': 'b', 'rssi': -75},
          {'id': 'c', 'rssi': -90},
        ],
      })!;
      expect(e.bleNewCount, 3);
      expect(e.bleTransmitters.length, 3);
      expect(e.untrusted, isTrue);
    });

    test('garbage counts drop the field, never the event', () {
      final e = FetchEvent.tryParseJson({
        'event': 'FUSED',
        'ble_trip': true,
        'ble_new': 9999,
        'ble_transmitters': 'not-a-list',
      })!;
      expect(e.bleNewCount, isNull);
      expect(e.bleTransmitters, isEmpty);
      expect(e.bleTrip, isTrue);
    });
  });

  group('estimate: distinct transmitters', () {
    test('three BLE ids + mmWave = three possible people, medium', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleTx: [_tx('a'), _tx('b'), _tx('c')]),
      ], _now);
      expect(est.possiblePeople, 3);
      expect(est.confidence, FetchEstimateConfidence.medium);
      expect(est.spokenBase, 'Three possible people');
      expect(est.displayLabel, contains('3 POSSIBLE PEOPLE'));
      expect(est.displayLabel, contains('MEDIUM CONFIDENCE'));
      expect(est.source, contains('3 distinct BLE transmitters'));
      expect(est.source, contains('mmWave'));
      expect(est.source, contains('never identity'));
    });

    test('same transmitter re-tripping is still one', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleTx: [_tx('a')]),
        _ev(_now.subtract(const Duration(seconds: 20)), bleTx: [_tx('a')]),
        _ev(_now.subtract(const Duration(seconds: 40)), bleTx: [_tx('a')]),
      ], _now);
      expect(est.possiblePeople, 1);
      expect(est.atLeast, isTrue); // mmWave floor, not a count
      expect(est.spokenBase, isNull);
    });

    test('distinct ids accumulate across events in the window', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleTx: [_tx('c')]),
        _ev(_now.subtract(const Duration(seconds: 30)), bleTx: [_tx('b')]),
        _ev(_now.subtract(const Duration(seconds: 60)), bleTx: [_tx('a')]),
        // Outside the 90 s window: not part of this scene.
        _ev(_now.subtract(const Duration(minutes: 5)), bleTx: [_tx('z')]),
      ], _now);
      expect(est.possiblePeople, 3);
    });

    test('BLE + Wi-Fi same devices: point is max, sum is range top', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleTx: [
          _tx('a'),
          _tx('b'),
          _tx('c')
        ], wifiTx: [
          _tx('w1', wifi: true),
          _tx('w2', wifi: true),
          _tx('w3', wifi: true),
        ]),
      ], _now);
      expect(est.possiblePeople, 3); // never 6 from double-counting
      expect(est.deviceRangeLow, 3);
      expect(est.deviceRangeHigh, 6);
      expect(est.displayLabel, contains('devices 3–6'));
    });

    test('radios alone speak as devices, low confidence', () {
      final est = estimateFetchPeople([
        _ev(_now, bleTx: [_tx('a'), _tx('b'), _tx('c')]),
      ], _now);
      expect(est.possiblePeople, 3);
      expect(est.spokenBase, 'Three new devices');
      expect(est.confidence, FetchEstimateConfidence.low);
    });

    test('count field + mic corroboration = possible people', () {
      final est = estimateFetchPeople([
        _ev(_now, mic: true, ble: true, bleNew: 3),
      ], _now);
      expect(est.possiblePeople, 3);
      expect(est.spokenBase, 'Sound, three possible people');
      expect(est.source, contains('mic'));
    });

    test('known/untripped transmitters never count', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleTx: [
          const FetchTransmitter(
              channel: FetchTripSensor.ble, key: 'deadbeef', tripped: false),
          _tx('a'),
        ]),
      ], _now);
      expect(est.possiblePeople, 1);
      expect(est.ble.distinct, 1);
    });

    test('crowd cap: 15 distinct caps at 10, labelled at-least', () {
      final est = estimateFetchPeople([
        _ev(_now,
            mmwave: true, bleTx: [for (var i = 0; i < 15; i++) _tx('dev$i')]),
      ], _now);
      expect(est.possiblePeople, fetchPeopleEstimateCap);
      expect(est.atLeast, isTrue);
      expect(est.source, contains('capped'));
    });
  });

  group('estimate: honest floors (never fake a count)', () {
    test('mmWave OT1 alone, re-tripping: at least one, never more', () {
      final est = estimateFetchPeople([
        for (var i = 0; i < 6; i++)
          _ev(_now.subtract(Duration(seconds: i * 10)), mmwave: true),
      ], _now);
      expect(est.possiblePeople, 1);
      expect(est.atLeast, isTrue);
      expect(est.source, contains('cannot count'));
      expect(est.spokenBase, isNull);
    });

    test('mic + accel cannot count people', () {
      final est = estimateFetchPeople([
        _ev(_now, mic: true, accel: true),
      ], _now);
      expect(est.possiblePeople, isNull);
      expect(est.displayLabel, contains('COUNT UNKNOWN'));
    });

    test('bare BLE trip bool: no distinct claim', () {
      final est = estimateFetchPeople([
        _ev(_now, ble: true, bleNearby: 15),
      ], _now);
      expect(est.possiblePeople, isNull);
      expect(est.ble.method, FetchDistinctMethod.tripOnly);
      expect(est.source, contains('no distinct count'));
    });

    test('quiet window: unknown, not "nobody there"', () {
      final est = estimateFetchPeople([_ev(_now)], _now);
      expect(est.possiblePeople, isNull);
      expect(est.source, contains('not proof nobody'));
    });

    test('other ball detections do not inflate this ball', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true),
        _ev(_now, ballId: 'ball2', bleTx: [_tx('a'), _tx('b'), _tx('c')]),
      ], _now, ballId: 'fetch');
      expect(est.possiblePeople, 1);
    });
  });

  group('estimate: count-delta on today\'s wire', () {
    test('ble_nearby 15 -> 18 on a BLE+mmWave trip = 3, low', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, ble: true, bleNearby: 18),
        _ev(_now.subtract(const Duration(minutes: 3)), bleNearby: 15),
      ], _now);
      expect(est.possiblePeople, 3);
      expect(est.ble.method, FetchDistinctMethod.countDelta);
      expect(est.confidence, FetchEstimateConfidence.low);
      expect(est.source, contains('rose 15→18'));
      expect(est.spokenBase, 'Three possible people');
    });

    test('count rise without that channel tripping does not count', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleNearby: 18),
        _ev(_now.subtract(const Duration(minutes: 3)), bleNearby: 15),
      ], _now);
      expect(est.possiblePeople, 1); // mmWave floor only
      expect(est.ble.distinct, 0);
    });

    test('no baseline = no delta claim', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, ble: true, bleNearby: 18),
      ], _now);
      expect(est.possiblePeople, 1);
      expect(est.ble.method, FetchDistinctMethod.tripOnly);
    });
  });

  group('review fixes: evidence must be a trip', () {
    test('transmitter list on a non-trip event does not count', () {
      final est = estimateFetchPeople([
        // Baseline scan context: ids listed, BLE tripwire quiet.
        FetchEvent(
          receivedAt: _now,
          mmwaveTrip: true,
          bleTransmitters: [_tx('a'), _tx('b'), _tx('c')],
        ),
      ], _now);
      expect(est.possiblePeople, 1); // mmWave floor only
      expect(est.ble.distinct, 0);
    });

    test('ble_new on a non-trip event does not count', () {
      final est = estimateFetchPeople([
        FetchEvent(receivedAt: _now, mmwaveTrip: true, bleNewCount: 3),
      ], _now);
      expect(est.possiblePeople, 1);
    });

    test('delta peak ignores later ambient rise on other trips', () {
      final est = estimateFetchPeople([
        _ev(_now, mmwave: true, bleNearby: 20), // ambient, no BLE trip
        _ev(_now.subtract(const Duration(seconds: 30)),
            ble: true, bleNearby: 16),
        _ev(_now.subtract(const Duration(minutes: 3)), bleNearby: 15),
      ], _now);
      expect(est.ble.distinct, 1); // 16-15, never 20-15
      expect(est.possiblePeople, 1);
    });

    test('capped count speaks "at least"', () {
      final est = estimateFetchPeople([
        _ev(_now,
            mmwave: true, bleTx: [for (var i = 0; i < 15; i++) _tx('dev$i')]),
      ], _now);
      expect(est.spokenBase, 'At least ten possible people');
    });
  });

  group('voice: multi-people phrases', () {
    test('three distinct + mmWave speaks "Three possible people"', () {
      final alerts = FetchVoiceAlerts();
      final e = _ev(_now, mmwave: true, bleTx: [_tx('a'), _tx('b'), _tx('c')]);
      expect(alerts.nextPhrase(e, now: _now, history: [e]),
          'Three possible people');
    });

    test('direction/distance suffix still applies, honestly', () {
      final alerts = FetchVoiceAlerts();
      // Ball ~12 m north of the operator.
      final e = _ev(_now,
          mmwave: true,
          bleTx: [_tx('a'), _tx('b'), _tx('c')],
          gpsFix: true,
          lat: 35.00011,
          lon: -79.0);
      final phrase = alerts.nextPhrase(e,
          now: _now,
          history: [e],
          operatorPosition: OperatorPosition(lat: 35.0, lon: -79.0, at: _now));
      expect(phrase, startsWith('Three possible people, north,'));
    });

    test('count rising inside repeat window speaks the new count', () {
      final alerts = FetchVoiceAlerts();
      final first = _ev(_now, mmwave: true, bleTx: [_tx('a')]);
      expect(alerts.nextPhrase(first, now: _now, history: [first]),
          'Possible person');
      final later = _now.add(const Duration(seconds: 5));
      final second =
          _ev(later, mmwave: true, bleTx: [_tx('a'), _tx('b'), _tx('c')]);
      expect(alerts.nextPhrase(second, now: later, history: [first, second]),
          'Three possible people');
      // Same scene again 5 s later: suppressed, not downgraded.
      final again = _now.add(const Duration(seconds: 10));
      final third =
          _ev(again, mmwave: true, bleTx: [_tx('a'), _tx('b'), _tx('c')]);
      expect(alerts.nextPhrase(third, now: again, history: [second, third]),
          isNull);
    });

    test('corroboration upgrade: devices -> possible people', () {
      final alerts = FetchVoiceAlerts();
      final radios = _ev(_now, bleTx: [_tx('a'), _tx('b'), _tx('c')]);
      expect(alerts.nextPhrase(radios, now: _now, history: [radios]),
          'Three new devices');
      final later = _now.add(const Duration(seconds: 5));
      final fused = _ev(later, mmwave: true, bleTx: [_tx('a')]);
      expect(alerts.nextPhrase(fused, now: later, history: [radios, fused]),
          'Three possible people');
    });

    test('per-ball: second ball scene is not suppressed by first', () {
      final alerts = FetchVoiceAlerts();
      final a = _ev(_now, mmwave: true, bleTx: [_tx('a'), _tx('b')]);
      expect(
          alerts.nextPhrase(a, now: _now, history: [a]), 'Two possible people');
      final b =
          _ev(_now, ballId: 'ball2', mmwave: true, bleTx: [_tx('x'), _tx('y')]);
      expect(
          alerts.nextPhrase(b, now: _now, history: [b]), 'Two possible people');
    });

    test('single mmWave still speaks the singular phrase', () {
      final alerts = FetchVoiceAlerts();
      final e = _ev(_now, mmwave: true);
      expect(alerts.nextPhrase(e, now: _now, history: [e]), 'Possible person');
    });
  });

  group('radar: multi-dot', () {
    test('three BLE transmitters + mmWave = 4 dots, labelled', () {
      final blips = fetchRadarBlips([
        _ev(_now, mmwave: true, bleTx: [
          _tx('a', rssi: -59),
          _tx('b', rssi: -71),
          _tx('c', rssi: -84),
        ]),
      ], _now);
      final ble = blips.where((b) => b.sensor == FetchTripSensor.ble).toList();
      expect(ble.length, 3);
      expect(blips.where((b) => b.sensor == FetchTripSensor.mmwave).length, 1);
      // Radio dots are background devices; the fused green point
      // is the person estimate (Jeremy, Dec 16 clutter cleanup).
      expect(ble.map((b) => b.label), [
        'BLE DEVICE 1 OF 3 (background — fused point is the person estimate)',
        'BLE DEVICE 2 OF 3 (background — fused point is the person estimate)',
        'BLE DEVICE 3 OF 3 (background — fused point is the person estimate)',
      ]);
      // Dots fan out around the channel slot: distinct angles.
      expect(ble.map((b) => b.slotAngle).toSet().length, 3);
      // Per-transmitter RSSI drives per-dot distance estimate.
      expect(ble[0].estDistanceM, closeTo(1.0, 0.2));
      expect(ble[2].estDistanceM, greaterThan(ble[0].estDistanceM!));
      expect(ble.first.estSource, contains('distinct BLE'));
    });

    test('uncorroborated multi-dots stay devices, not people', () {
      final blips = fetchRadarBlips([
        _ev(_now, bleTx: [_tx('a'), _tx('b')]),
      ], _now);
      expect(blips.map((b) => b.label),
          ['NEW BLE DEVICE 1 OF 2', 'NEW BLE DEVICE 2 OF 2']);
    });

    test('count-delta draws that many dots on today\'s wire', () {
      final blips = fetchRadarBlips([
        _ev(_now, mmwave: true, ble: true, bleNearby: 18),
        _ev(_now.subtract(const Duration(minutes: 3)), bleNearby: 15),
      ], _now);
      expect(blips.where((b) => b.sensor == FetchTripSensor.ble).length, 3);
    });

    test('no distinct data: one dot per channel, as before', () {
      final blips = fetchRadarBlips([
        _ev(_now, mmwave: true, ble: true, bleNearby: 15),
      ], _now);
      expect(blips.length, 2);
      expect(blips.singleWhere((b) => b.sensor == FetchTripSensor.ble).label,
          'NEW BLE DEVICE NEARBY');
    });

    test('dot ages by its own transmitter; stale transmitter dropped', () {
      final blips = fetchRadarBlips([
        _ev(_now, bleTx: [_tx('b')]),
        _ev(_now.subtract(const Duration(seconds: 20)), bleTx: [_tx('a')]),
        _ev(_now.subtract(const Duration(seconds: 60)), bleTx: [_tx('z')]),
      ], _now);
      final ages = blips.map((b) => b.age.inSeconds).toSet();
      expect(ages, containsAll([0, 20]));
      expect(ages, isNot(contains(60))); // no stale dot staying
    });
  });
}
