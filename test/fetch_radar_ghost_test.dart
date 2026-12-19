import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';

void main() {
  final now = DateTime(2026, 12, 16, 11, 26);
  FetchEvent ev(int agoS, {double rms = 30000, bool mic = false}) => FetchEvent(
        receivedAt: now.subtract(Duration(seconds: agoS)),
        mmwaveTrip: true,
        micTrip: mic,
        micRms: rms,
      );

  test('steady ambient mmWave static: demoted, not removed', () {
    final events = [
      for (var i = 11; i >= 0; i--) ev(i, rms: 30000 + (i % 2) * 800)
    ];
    expect(fetchRadarGhostSuppressed(events, now), isTrue);
    final b = fetchRadarBlips(events, now)
        .singleWhere((b) => b.sensor == FetchTripSensor.mmwave);
    // Clutter or still person: visible but not prominent.
    expect(b.prominent, isFalse);
    expect(b.label, contains('STATIC'));
    expect(b.confidence, lessThan(0.35));
  });

  test('real movement with mic trips/variance not suppressed', () {
    final events = [
      for (var i = 11; i >= 0; i--)
        ev(i, rms: i.isEven ? 25000 : 180000, mic: i.isEven),
    ];
    expect(fetchRadarGhostSuppressed(events, now), isFalse);
    expect(
        fetchRadarBlips(events, now)
            .where((b) => b.sensor == FetchTripSensor.mmwave),
        isNotEmpty);
  });

  test('short burst never suppressed (track-hold)', () {
    final events = [ev(2), ev(1), ev(0)];
    expect(fetchRadarGhostSuppressed(events, now), isFalse);
  });
}
