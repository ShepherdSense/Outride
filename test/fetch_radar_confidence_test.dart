/// Generic improvements (Jeremy Dec 16, YOLO scratched):
/// confidence thresholding, non-max suppression of duplicate
/// detections, track smoothing. No YOLO code/weights.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';

void main() {
  final now = DateTime(2026, 12, 16, 12, 32);

  FetchRadarBlip blip(FetchTripSensor s, double conf,
          {double angle = -1.57, double dist = 5, int slot = 0}) =>
      FetchRadarBlip(
        sensor: s,
        at: now,
        age: Duration.zero,
        label: 'x',
        estDistanceM: dist,
        estMaxM: null,
        estSource: 'test',
        slotIndex: slot,
        slotCount: 3,
        confidence: conf,
        angleOverride: angle,
      );

  test('confidence: fresh corroborated mmWave high, stale radio low', () {
    expect(
        fetchRadarConfidence(FetchTripSensor.mmwave, Duration.zero,
            corroborated: true),
        greaterThan(0.9));
    expect(
        fetchRadarConfidence(FetchTripSensor.ble, const Duration(seconds: 28)),
        lessThan(fetchRadarIconConfidenceThreshold));
    // Aging mmWave (15 s) still above display threshold.
    expect(
        fetchRadarConfidence(
            FetchTripSensor.mmwave, const Duration(seconds: 15)),
        greaterThan(fetchRadarConfidenceThreshold));
  });

  test('visible filter drops stale low-confidence bottom icons', () {
    final visible = fetchRadarVisibleBlips([
      blip(FetchTripSensor.ble, 0.20),
      blip(FetchTripSensor.mmwave, 0.90),
    ]);
    expect(visible.single.sensor, FetchTripSensor.mmwave);
  });

  test('NMS: duplicate cross-channel detection keeps higher confidence', () {
    final kept = fetchRadarNonMaxSuppress([
      blip(FetchTripSensor.mic, 0.55),
      blip(FetchTripSensor.mmwave, 0.95),
    ]);
    expect(kept.single.sensor, FetchTripSensor.mmwave);
  });

  test('NMS: distinct transmitters same channel never suppressed', () {
    final kept = fetchRadarNonMaxSuppress([
      blip(FetchTripSensor.ble, 0.5, slot: 0),
      blip(FetchTripSensor.ble, 0.5, slot: 1),
      blip(FetchTripSensor.ble, 0.5, slot: 2),
    ]);
    expect(kept.length, 3);
  });

  test('NMS never deletes prominent fused dot (accel overlap)', () {
    final fused = FetchRadarBlip(
      sensor: FetchTripSensor.mmwave,
      at: now,
      age: Duration.zero,
      label: 'fused',
      estDistanceM: null,
      estMaxM: 8,
      estSource: 'test',
      prominent: true,
      confidence: 0.60,
      displayDistanceM: 1.2,
      angleOverride: -1.5708,
    );
    final kept = fetchRadarNonMaxSuppress(
        [blip(FetchTripSensor.accel, 0.75, dist: 0), fused]);
    expect(kept.any((b) => b.sensor == FetchTripSensor.mmwave), isTrue);
    expect(kept.length, 2);
  });

  test('track smoothing: single loud spike does not teleport dot', () {
    FetchEvent ev(int ago, double rms) => FetchEvent(
          receivedAt: now.subtract(Duration(seconds: ago)),
          mmwaveTrip: true,
          micRms: rms,
        );
    final steady = fetchRadarBlips(
            [ev(3, 30000), ev(2, 30000), ev(1, 30000), ev(0, 30000)], now)
        .singleWhere((b) => b.sensor == FetchTripSensor.mmwave);
    final spiked = fetchRadarBlips(
            [ev(3, 30000), ev(2, 30000), ev(1, 30000), ev(0, 900000)], now)
        .singleWhere((b) => b.sensor == FetchTripSensor.mmwave);
    expect((spiked.displayDistanceM! - steady.displayDistanceM!).abs(),
        lessThan(0.7));
  });
}
