/// AryaOS cooperative-track ingest tests (EXPERIMENTAL).
///
/// Invariants: classification by source shape, friendly/ground
/// refused, disabled = nothing kept, coincidence upgrade-only,
/// dedupe by identity claim, exclusion of already-held serials,
/// and a cooperative track alone never originates anything.
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/aryaos_cot.dart';
import 'package:outride/services/cot_listener.dart';
import 'package:outride/state/app_state.dart';

String _event({
  required String uid,
  required String callsign,
  required String type,
  DateTime? time,
  double lat = 35.052100,
  double lon = -78.878900,
  String remarks = '',
}) {
  final ts = (time ?? DateTime.now().toUtc()).toIso8601String();
  return '<event version="2.0" uid="$uid" type="$type"'
      ' time="$ts" start="$ts" stale="$ts" how="m-g">'
      '<point lat="$lat" lon="$lon" hae="120.0" ce="25.0" le="25.0"/>'
      '<detail><contact callsign="$callsign"/>'
      '<track course="90.0" speed="40.0"/>'
      '<remarks>$remarks</remarks></detail></event>';
}

CotListener _listener({bool cooperative = true}) => CotListener(
    config: CotListenerConfig(
        enabled: true, cooperativeEnabled: cooperative));

void main() {
  DateTime now() => DateTime.now().toUtc();
  DateTime fresh(DateTime n) => n.subtract(const Duration(seconds: 5));

  group('classifyCooperative', () {
    test('ADS-B air type classifies adsb', () {
      expect(
          classifyCooperative(
              uid: 'ICAO-A1B2C3',
              callsign: 'DAL123',
              type: 'a-n-A-C-F'),
          AryaSource.adsb);
    });

    test('AIS sea type classifies ais', () {
      expect(
          classifyCooperative(
              uid: 'MMSI-123456789',
              callsign: 'VESSEL',
              type: 'a-n-S-X-M'),
          AryaSource.ais);
    });

    test('DroneID marker wins over type shape', () {
      expect(
          classifyCooperative(
              uid: 'dji-1581F5FHJ229R00N3K7P',
              callsign: 'DJI',
              type: 'a-u-A-M-H-Q',
              remarks: 'DroneID'),
          AryaSource.droneId);
    });

    test('Remote ID marker classifies remoteId', () {
      expect(
          classifyCooperative(
              uid: 'rid-ABC123XYZ',
              callsign: 'UAS',
              type: 'a-u-A-M-H-Q',
              remarks: 'ASTM Remote ID'),
          AryaSource.remoteId);
    });

    test('bare air type without marker/identity refused (B2)', () {
      // Any TAK user can emit this, including Outride itself.
      expect(
          classifyCooperative(
              uid: 'OUTRIDE-1', callsign: 'OUTRIDE-1', type: 'a-u-A'),
          isNull);
      expect(
          classifyCooperative(
              uid: 'someone', callsign: 'VIPER', type: 'a-n-A-C-F'),
          isNull);
      expect(
          classifyCooperative(
              uid: 'x', callsign: 'HOSTILE', type: 'a-h-A-M-H-Q'),
          isNull);
    });

    test('callsign substring is not a marker (S3)', () {
      expect(
          classifyCooperative(
              uid: 'x1', callsign: 'KAISER', type: 'a-n-S-X-M'),
          isNull);
    });

    test('AryaOS provenance + adsbcot type classifies', () {
      expect(
          classifyCooperative(
              uid: 'abc123',
              callsign: 'DAL123',
              type: 'a-n-A-C-F',
              remarks: 'host aryaos-1a2b'),
          AryaSource.adsb);
    });

    test('friendly and ground refused', () {
      expect(
          classifyCooperative(
              uid: 'x', callsign: 'VIPER', type: 'a-f-A-M-H'),
          isNull);
      expect(
          classifyCooperative(
              uid: 'x', callsign: 'TRUCK', type: 'a-n-G-E-V'),
          isNull);
    });
  });

  group('listener cooperative collection', () {
    test('disabled keeps nothing', () {
      final l = _listener(cooperative: false);
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'ICAO-A1B2C3',
              callsign: 'DAL123',
              type: 'a-n-A-C-F',
              time: fresh(n))),
          n);
      expect(l.cooperativeTracks, isEmpty);
      expect(l.cooperativeCount, 0);
    });

    test('ADS-B event kept with identity claim', () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'ICAO-A1B2C3',
              callsign: 'DAL123',
              type: 'a-n-A-C-F',
              time: fresh(n))),
          n);
      final t = l.cooperativeTracks.single;
      expect(t.source, AryaSource.adsb);
      expect(t.identityClaim, 'A1B2C3');
      expect(t.courseDeg, 90.0);
      expect(t.speedMps, 40.0);
      expect(l.cooperativeCount, 1);
    });

    test('same identity heard twice is one track', () {
      final l = _listener();
      final n = now();
      for (var i = 0; i < 2; i++) {
        l.handleDatagram(
            utf8.encode(_event(
                uid: 'ICAO-A1B2C3',
                callsign: 'DAL123',
                type: 'a-n-A-C-F',
                time: fresh(n),
                lat: 35.052100 + i * 0.001)),
            n);
      }
      expect(l.cooperativeTracks, hasLength(1));
    });

    test('coincidence upgrade-only; no track nearby = nothing',
        () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'ICAO-A1B2C3',
              callsign: 'DAL123',
              type: 'a-n-A-C-F',
              time: fresh(n))),
          n);
      final near = l.checkCooperativeCoincidence(
          [const TrackPosition(id: 't1', lat: 35.052100, lon: -78.878900)],
          n);
      expect(near, hasLength(1));
      expect(near.single.boost, kCooperativeBoost);
      expect(near.single.boost, greaterThanOrEqualTo(0));
      final far = l.checkCooperativeCoincidence(
          [const TrackPosition(id: 't1', lat: 36.0, lon: -79.0)], n);
      expect(far, isEmpty);
      expect(l.checkCooperativeCoincidence(const [], n), isEmpty);
    });

    test('excluded dedupe key never corroborates twice', () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'rid-ABC123XYZ9',
              callsign: 'UAS',
              type: 'a-u-A-M-H-Q',
              remarks: 'Remote ID',
              time: fresh(n))),
          n);
      final key = l.cooperativeTracks.single.dedupeKey;
      final coins = l.checkCooperativeCoincidence(
          [const TrackPosition(id: 't1', lat: 35.052100, lon: -78.878900)],
          n,
          excludeDedupeKeys: {key});
      expect(coins, isEmpty);
    });

    test('aryaosEnabled survives settings round-trip, default off',
        () {
      expect(AppSettings().aryaosEnabled, isFalse);
      final restored = AppSettings()
        ..applyJson(AppSettings(aryaosEnabled: true).toJson());
      expect(restored.aryaosEnabled, isTrue);
    });

    test('AryaOS-only does not collect emitters/platforms (B1)',
        () {
      final l = CotListener(
          config: const CotListenerConfig(
              enabled: true,
              cooperativeEnabled: true,
              emitterEnabled: false));
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'PREDATOR-X1',
              callsign: 'PREDATOR-X1',
              type: 'a-u-A',
              time: fresh(n))),
          n);
      expect(l.activeEmitters, isEmpty);
      expect(l.platformObservations, isEmpty);
      expect(l.cooperativeTracks, isEmpty);
      expect(
          l.checkCoincidence(
              [const TrackPosition(
                  id: 't1', lat: 35.052100, lon: -78.878900)],
              n),
          isEmpty);
    });

    test('own OUTRIDE emit never self-corroborates (B2)', () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'OUTRIDE-1',
              callsign: 'OUTRIDE-1',
              type: 'a-u-A',
              remarks: 'ADS-B aryaos-1a2b',
              time: fresh(n))),
          n);
      expect(l.cooperativeTracks, isEmpty);
    });

    test('AIS vessel listed but never votes on air track (S5)',
        () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: '123456789',
              callsign: 'VESSEL',
              type: 'a-u-S-X-M',
              time: fresh(n))),
          n);
      expect(l.cooperativeTracks.single.source, AryaSource.ais);
      expect(
          l.checkCooperativeCoincidence(
              [const TrackPosition(
                  id: 't1', lat: 35.052100, lon: -78.878900)],
              n),
          isEmpty);
    });

    test('evidence wording never says confirmed', () {
      final l = _listener();
      final n = now();
      l.handleDatagram(
          utf8.encode(_event(
              uid: 'ICAO-A1B2C3',
              callsign: 'DAL123',
              type: 'a-n-A-C-F',
              time: fresh(n))),
          n);
      final line =
          cooperativeEvidenceLine(l.cooperativeTracks.single, 12);
      expect(line, contains('coincident'));
      expect(line, contains('not confirmed'));
      expect(line, contains('ADS-B'));
    });
  });
}
