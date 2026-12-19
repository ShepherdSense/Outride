library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/services/operator_reference.dart';

void main() {
  final now = DateTime.now();
  OperatorReference ref({double? front, String source = 'iphone'}) =>
      OperatorReference(
          receivedAt: now,
          source: source,
          fix: true,
          lat: 35.001,
          lon: -79.0,
          headingDeg: 90,
          ballFrontHeadingDeg: front,
          ballFrontHeadingAt: front == null ? null : now);

  test('parse: phone ref, heading normalized, null island rejected', () {
    final r = OperatorReference.tryParseJson({
      'type': 'operator_ref',
      'source': 'android',
      'fix': true,
      'lat': 35.0,
      'lon': -79.0,
      'heading_deg': 450,
      'heading_reference': 'true',
    }, now: now)!;
    expect(r.headingDeg, 90);
    expect(r.hasPosition, isTrue);
    expect(
        OperatorReference.tryParseJson({
          'type': 'operator_ref',
          'fix': true,
          'lat': 0,
          'lon': 0,
        }, now: now)!
            .hasPosition,
        isFalse);
  });

  test('operator bearing only with both GPS fixes', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(
        receivedAt: now,
        mmwaveTrip: true,
        gpsFix: true,
        lat: 35.0,
        lon: -79.0));
    d.operatorRefForTest(ref());
    final op = fetchRadarOperator(d, now)!;
    expect(op.bearingDeg, closeTo(0, 2)); // operator north of ball
    expect(op.distanceM, closeTo(111, 5));
    final d2 = FetchDriver();
    d2.ingestForTest(FetchEvent(receivedAt: now, mmwaveTrip: true));
    d2.operatorRefForTest(ref());
    expect(fetchRadarOperator(d2, now), isNull); // ball no fix
  });

  test('placement heading gives compass sector, accel invalidates', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(receivedAt: now, mmwaveTrip: true));
    d.operatorRefForTest(ref(front: 90));
    expect(fetchRadarDirectionLabel(d, now), contains('sector 030°-150°'));
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(const Duration(seconds: 10)), accelTrip: true));
    expect(fetchRadarDirectionLabel(d, now.add(const Duration(seconds: 11))),
        contains('INVALID'));
  });

  test('placement heading without timestamp gives no sector', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(receivedAt: now, mmwaveTrip: true));
    d.operatorRefForTest(OperatorReference(
        receivedAt: now,
        source: 'iphone',
        fix: false,
        headingDeg: 90,
        ballFrontHeadingDeg: 90));
    expect(fetchRadarDirectionLabel(d, now), isNot(contains('sector 030')));
  });

  test('device heading alone never orients ball', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(receivedAt: now, mmwaveTrip: true));
    d.operatorRefForTest(ref(source: 'computer'));
    final label = fetchRadarDirectionLabel(d, now);
    expect(label, contains('does not orient the ball'));
    expect(label, contains('NOT a compass bearing'));
  });
}
