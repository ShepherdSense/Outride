import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/services/fetch_map_marker.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/services/gps_positioning.dart';

void main() {
  final now = DateTime(2026, 12, 15, 15, 0);
  final origin = GpsOrigin(lat: 35.0, lon: -79.0);
  FetchGpsStatus gps({bool fix = true, double? lat = 35.018, double? lon = -79.0, Duration age = const Duration(seconds: 5)}) =>
      FetchGpsStatus(receivedAt: now.subtract(age), gpsFix: fix, lat: lat, lon: lon, sats: 7);

  test('2 km north: marker, distance, bearing from operator', () {
    final m = buildFetchMapMarker(gps: gps(), origin: origin,
        reference: (lat: 35.0, lon: -79.0), referenceLabel: 'YOU', now: now);
    expect(m, isNotNull);
    expect(m!.distanceM, inInclusiveRange(1950, 2050));
    expect(m.bearingDeg, closeTo(0, 1));
    expect(m.label, contains('FETCH'));
    expect(m.label, contains('KM'));
    expect(m.label, contains('FROM YOU'));
    expect(m.y, greaterThan(1900));
  });

  test('east bearing 090', () {
    final m = buildFetchMapMarker(gps: gps(lat: 35.0, lon: -78.97), origin: origin,
        reference: (lat: 35.0, lon: -79.0), referenceLabel: 'DEFENDED', now: now);
    expect(m!.bearingDeg, closeTo(90, 2));
    expect(m.label, contains('E'));
  });

  test('no fix / no coords / no origin / old report: no marker', () {
    expect(buildFetchMapMarker(gps: gps(fix: false, lat: null, lon: null), origin: origin, now: now), isNull);
    expect(buildFetchMapMarker(gps: gps(lat: null), origin: origin, now: now), isNull);
    expect(buildFetchMapMarker(gps: gps(), origin: null, now: now), isNull);
    expect(buildFetchMapMarker(gps: gps(age: const Duration(minutes: 11)), origin: origin, now: now), isNull);
    expect(buildFetchMapMarker(gps: gps(lat: 0, lon: 0), origin: origin, now: now), isNull);
    expect(buildFetchMapMarker(gps: null, origin: origin, now: now), isNull);
  });

  test('stale and untrusted are labelled, still plotted', () {
    final m = buildFetchMapMarker(gps: gps(age: const Duration(minutes: 3)),
        origin: origin, untrusted: true, now: now);
    expect(m!.stale, isTrue);
    expect(m.label, contains('STALE'));
    expect(m.label, contains('UNTRUSTED'));
    expect(m.distanceM, isNull); // no reference, no invented distance
  });

  test('status explains missing marker honestly', () {
    expect(fetchMapStatus(hasDriver: false, gps: null, origin: origin, marker: null, now: now), isNull);
    expect(fetchMapStatus(hasDriver: true, gps: gps(fix: false, lat: null, lon: null), origin: origin, marker: null, now: now),
        contains('NO GPS POSITION'));
    expect(fetchMapStatus(hasDriver: true, gps: gps(), origin: null, marker: null, now: now),
        contains('NO MAP ORIGIN'));
  });

  test('meshed other ball parses id/mesh/links, primary stays fetch', () {
    final e = FetchEvent.tryParseBinaryJson({
      'type': 'sensor_obs', 'obs': 'BINARY',
      'sensor': 'lr20:fetch-ball:bravo', 'triggered': true,
      'via': 'meshtastic', 'mesh_links': ['fetch', 'meshtastic:!a1b2c3d4'],
      'lat': 35.02, 'lon': -79.0,
    }, receivedAt: DateTime.now());
    expect(e, isNotNull);
    expect(e!.ballId, 'bravo');
    expect(e.meshed, isTrue);
    expect(e.meshLinks, contains('meshtastic:!a1b2c3d4'));
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(receivedAt: DateTime.now(), gpsFix: true, lat: 35.01, lon: -79.0));
    d.ingestForTest(e);
    expect(d.primaryBallId, 'fetch');
    expect(d.ballIds, ['fetch', 'bravo']);
    expect(d.gpsByBall['bravo']!.meshed, isTrue);
  });
}
