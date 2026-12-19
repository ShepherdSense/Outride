/// Fused green dot movement (Jeremy, Dec 16): dot was parked at
/// the fixed 8 m zone bound / fixed slot angle despite continuous
/// fused events. It must follow the newest trail point, move with
/// signal strength/variance + corroboration mix (approx, labelled),
/// and fade/disappear when nothing is there.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';

void main() {
  final now = DateTime(2026, 12, 16, 11, 8);

  FetchEvent ev(int agoS,
          {double? micRms, bool mic = false, bool ble = false}) =>
      FetchEvent(
        receivedAt: now.subtract(Duration(seconds: agoS)),
        mmwaveTrip: true,
        micTrip: mic,
        bleTrip: ble,
        micRms: micRms,
      );

  FetchRadarBlip fused(List<FetchEvent> events) => fetchRadarBlips(events, now)
      .singleWhere((b) => b.sensor == FetchTripSensor.mmwave);

  test('louder/nearer signal moves dot inward, quieter outward', () {
    final far = fused(
        [ev(2, micRms: 25000), ev(1, micRms: 25000), ev(0, micRms: 25000)]);
    final near = fused([
      ev(2, micRms: 250000, mic: true),
      ev(1, micRms: 250000, mic: true),
      ev(0, micRms: 250000, mic: true)
    ]);
    expect(near.displayDistanceM, lessThan(far.displayDistanceM! - 2));
    expect(near.radiusFrac, lessThan(far.radiusFrac));
    // Approx labelled, measured range still honestly null.
    expect(near.estDistanceM, isNull);
    expect(near.estLabel, contains('APPROX'));
    expect(near.estSource, contains('not a measured range'));
  });

  test('walking series: head follows newest trail point, trail shows path', () {
    // Approaching: mic rising over time.
    final b = fused([
      ev(5, micRms: 20000),
      ev(4, micRms: 30000),
      ev(3, micRms: 50000),
      ev(2, micRms: 90000, mic: true),
      ev(1, micRms: 150000, mic: true),
      ev(0, micRms: 220000, mic: true),
    ]);
    expect(b.trailPoints.length, greaterThan(3));
    // Head is newest trail point.
    expect(b.trailPoints.first.frac, closeTo(b.radiusFrac, 0.001));
    expect(b.trailPoints.first.angle, closeTo(b.angle, 0.001));
    // Path actually travelled inward.
    expect(b.trailPoints.last.frac, greaterThan(b.trailPoints.first.frac));
  });

  test('angle stays front-sector centre, never fabricated from omni', () {
    final micSide = fused(
        [ev(1, micRms: 80000, mic: true), ev(0, micRms: 80000, mic: true)]);
    final bleSide = fused(
        [ev(1, micRms: 80000, ble: true), ev(0, micRms: 80000, ble: true)]);
    expect(micSide.angle, closeTo(-1.5708, 0.001));
    expect(bleSide.angle, closeTo(micSide.angle, 0.001));
  });

  test('bare OT1 with no signal data stays zone-only, no fake proxy', () {
    final b = fused([ev(0)]);
    expect(b.displayDistanceM, isNull);
    expect(b.estLabel, 'EST ≤8 M');
  });

  test('fades with age and disappears when nothing there', () {
    final fresh = fused([ev(0, micRms: 80000)]);
    final aging = fused([ev(15, micRms: 80000)]);
    expect(aging.strength, lessThan(fresh.strength * 0.4));
    // 25 s after last trip: gone, no stale dot staying.
    expect(fetchRadarBlips([ev(25, micRms: 80000)], now), isEmpty);
    expect(fetchRadarBlips([ev(60, micRms: 80000)], now), isEmpty);
  });
}
// (ghost tests appended in main via group below is not possible;
// see fetch_radar_ghost_test.dart)
