/// Sensor facing / true compass (Jeremy Dec 16: turned mmWave
/// 180, dots unchanged; true compass required). Ball has no
/// magnetometer: facing is declared (dial or placement
/// heading, degrees TRUE), radar rotates with it, accel move
/// invalidates, magnetic without declination cannot orient.
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/services/operator_reference.dart';

void main() {
  final now = DateTime.now();

  test('facing 180 rotates scope half a turn (dots flip)', () {
    expect(fetchRadarScopeRotationRad(null), 0);
    expect(fetchRadarScopeRotationRad(0), 0);
    expect(fetchRadarScopeRotationRad(180), closeTo(math.pi, 0.001));
    expect(fetchRadarScopeRotationRad(90), closeTo(math.pi / 2, 0.001));
  });

  test('declared facing known, label true, sector follows', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(receivedAt: now, mmwaveTrip: true));
    expect(fetchRadarFacingDeg(d, now), isNull);
    d.setSensorFacing(180, at: now);
    expect(fetchRadarFacingDeg(d, now), 180);
    expect(fetchRadarFacingLabel(d, now), contains('180° TRUE S'));
    expect(fetchRadarDirectionLabel(d, now), contains('sector 120°-240°'));
    // Flip back: radar turns with sensor.
    d.setSensorFacing(0, at: now);
    expect(fetchRadarDirectionLabel(d, now), contains('sector 300°-060°'));
  });

  test('accel move after settling grace invalidates facing', () {
    final d = FetchDriver();
    d.setSensorFacing(90, at: now);
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(const Duration(seconds: 2)), accelTrip: true));
    expect(
        fetchRadarFacingDeg(d, now.add(const Duration(seconds: 3))), 90);
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(const Duration(seconds: 10)), accelTrip: true));
    expect(fetchRadarFacingDeg(d, now.add(const Duration(seconds: 11))),
        isNull);
    expect(fetchRadarFacingLabel(d, now.add(const Duration(seconds: 11))),
        contains('UNKNOWN'));
  });

  test('magnetic + declination converts to true; without, no orient', () {
    final converted = OperatorReference.tryParseJson({
      'type': 'operator_ref',
      'source': 'iphone',
      'fix': false,
      'heading_reference': 'magnetic',
      'declination_deg': -8,
      'heading_deg': 98,
      'ball_front_heading_deg': 188,
      'ball_front_heading_at': now.millisecondsSinceEpoch ~/ 1000,
    }, now: now)!;
    expect(converted.headingDeg, 90); // 98 magnetic - 8 decl = 90 true
    expect(converted.ballFrontHeadingDeg, 180);

    final raw = OperatorReference.tryParseJson({
      'type': 'operator_ref',
      'source': 'iphone',
      'fix': false,
      'heading_reference': 'magnetic',
      'heading_deg': 98,
      'ball_front_heading_deg': 188,
    }, now: now)!;
    expect(raw.headingDeg, isNull);
    expect(raw.ballFrontHeadingDeg, isNull);
  });

  test('old placement refresh does not clobber newer manual dial', () {
    final d = FetchDriver();
    d.setSensorFacing(180, at: now);
    d.setSensorFacing(90,
        source: 'iphone', at: now.subtract(const Duration(seconds: 30)));
    expect(fetchRadarFacingDeg(d, now), 180);
  });

  test('invalidated facing latched clear, cannot revive', () {
    final d = FetchDriver();
    d.setSensorFacing(90, at: now);
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(const Duration(seconds: 10)), accelTrip: true));
    expect(d.sensorFacingDeg, isNull);
    expect(fetchRadarFacingDeg(d, now.add(const Duration(hours: 1))),
        isNull);
  });

  test('phone magnetic without reference cannot orient', () {
    final r = OperatorReference.tryParseJson({
      'type': 'operator_ref',
      'source': 'iphone',
      'fix': false,
      'heading_deg': 98,
      'ball_front_heading_deg': 188,
    }, now: now)!;
    expect(r.ballFrontHeadingDeg, isNull);
  });

  test('explicit true heading wins over magnetic', () {
    final r = OperatorReference.tryParseJson({
      'type': 'operator_ref',
      'fix': false,
      'heading_reference': 'magnetic',
      'heading_deg': 98,
      'heading_true_deg': 90,
    }, now: now)!;
    expect(r.headingDeg, 90);
  });
}
