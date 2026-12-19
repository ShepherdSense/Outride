import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_people_estimate.dart';

void main() {
  final now = DateTime(2026, 12, 16, 10, 30);
  FetchEvent ev(Duration ago,
          {bool mm = false, bool mic = false, bool ble = false}) =>
      FetchEvent(
        receivedAt: now.subtract(ago),
        mmwaveTrip: mm,
        micTrip: mic,
        bleTrip: ble,
      );

  test('mmWave fresh + mic corroboration = front sector LOW, presence corroborated', () {
    final d = estimateFetchDirection(
        [ev(Duration.zero, mm: true), ev(Duration.zero, mic: true)], now);
    expect(d.label, contains('FRONT SECTOR'));
    expect(d.label, contains('LOW')); expect(d.label, contains('presence corroborated'));
    expect(d.label, contains('NOT a compass bearing'));
  });
  test('mmWave alone = front sector LOW', () {
    final d = estimateFetchDirection([ev(Duration.zero, mm: true)], now);
    expect(d.label, contains('LOW'));
  });
  test('omni only = direction unknown, no sector claimed', () {
    final d = estimateFetchDirection(
        [ev(Duration.zero, mic: true), ev(Duration.zero, ble: true)], now);
    expect(d.label, contains('DIRECTION UNKNOWN'));
    expect(d.confidence, isNull);
  });
  test('stale radio dot dropped as clutter, fresh mmWave prominent', () {
    final blips = fetchRadarBlips([
      ev(const Duration(seconds: 90), ble: true),
      ev(Duration.zero, mm: true),
    ], now);
    expect(blips.any((b) => b.sensor == FetchTripSensor.ble), isFalse);
    final mm = blips.singleWhere((b) => b.sensor == FetchTripSensor.mmwave);
    expect(mm.prominent, isTrue);
    expect(mm.estMaxM, 8.0);
  });
  test('rings scope is 15 m', () {
    expect(fetchRadarMaxM, 15.0);
  });
}
