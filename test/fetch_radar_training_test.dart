/// Training-walk calibration (Jeremy solo circling table, foam
/// on mic, Dec 16 13:08 EST): 149 fused events, mmWave 99%,
/// mic 72%, BLE 20%, Wi-Fi 2%, accel 0. One person = one
/// prominent fused dot; mic primary proxy, BLE nudge, Wi-Fi
/// bonus only, radio-only corroboration never resurrects ghost.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';

void main() {
  final now = DateTime(2026, 12, 16, 13, 12);

  FetchEvent ev(int agoS,
          {double rms = 80000,
          bool mic = true,
          bool ble = false,
          double? bleRssi,
          bool wifi = false,
          double? wifiRssi}) =>
      FetchEvent(
        receivedAt: now.subtract(Duration(seconds: agoS)),
        mmwaveTrip: true,
        micTrip: mic,
        micRms: rms,
        bleTrip: ble,
        bleRssi: bleRssi,
        wifiTrip: wifi,
        wifiRssi: wifiRssi,
      );

  FetchRadarBlip fused(List<FetchEvent> events) => fetchRadarBlips(events, now)
      .singleWhere((b) => b.sensor == FetchTripSensor.mmwave);

  test('confidence order follows training rates', () {
    double c(FetchTripSensor s) =>
        fetchRadarConfidence(s, Duration.zero, corroborated: true);
    expect(c(FetchTripSensor.mmwave), greaterThan(c(FetchTripSensor.mic)));
    expect(c(FetchTripSensor.mic), greaterThan(c(FetchTripSensor.ble)));
    expect(c(FetchTripSensor.ble), greaterThan(c(FetchTripSensor.wifi)));
    // Wi-Fi alone: below icon threshold, no parked icon.
    expect(fetchRadarConfidence(FetchTripSensor.wifi, Duration.zero),
        lessThan(fetchRadarIconConfidenceThreshold));
  });

  test('solo-walk pattern: one prominent fused dot, not suppressed', () {
    // 20 events at training rates: mic 14/20, BLE 4/20, Wi-Fi 0.
    final events = [
      for (var i = 19; i >= 0; i--)
        ev(i, mic: i % 10 < 7, ble: i % 5 == 0, bleRssi: -70),
    ];
    final blips = fetchRadarBlips(events, now);
    final prominent = blips.where((b) => b.prominent).toList();
    expect(prominent.length, 1);
    expect(prominent.single.sensor, FetchTripSensor.mmwave);
    expect(fetchRadarGhostSuppressed(events, now), isFalse);
  });

  test('rare Wi-Fi RSSI cannot hijack mic distance', () {
    final micOnly = fused([ev(2), ev(1), ev(0)]);
    // Wi-Fi RSSI claiming ~0.5 m on newest event.
    final wifiHijack =
        fused([ev(2), ev(1), ev(0, wifi: true, wifiRssi: -52)]);
    expect(
        (wifiHijack.displayDistanceM! - micOnly.displayDistanceM!).abs(),
        lessThan(0.35));
  });

  test('BLE RSSI nudges but does not override mic', () {
    final micOnly = fused([ev(2), ev(1), ev(0)]);
    final bleNudge = fused([
        ev(2, ble: true, bleRssi: -52),
        ev(1, ble: true, bleRssi: -52),
        ev(0, ble: true, bleRssi: -52)
      ]);
    final shift =
        (bleNudge.displayDistanceM! - micOnly.displayDistanceM!).abs();
    expect(shift, greaterThan(0.01));
    expect(shift, lessThan(0.8));
  });

  test('ghost: periodic BLE alone does not break suppression', () {
    // Steady ambient mic below trip, BLE trips 25% (nearby device).
    final events = [
      for (var i = 11; i >= 0; i--)
        ev(i,
            rms: 30000 + (i % 2) * 800,
            mic: false,
            ble: i % 4 == 0,
            bleRssi: -65),
    ];
    expect(fetchRadarGhostSuppressed(events, now), isTrue);
  });

  test('velocity clamp uses real spacing: dot can travel', () {
    // Far then near over 4 s: dot must move metres, not be
    // capped at 0.125 m/event by a zero dt.
    final b = fused([
      ev(6, rms: 22000, mic: false),
      ev(5, rms: 22000, mic: false),
      ev(4, rms: 22000, mic: false),
      ev(2, rms: 250000),
      ev(1, rms: 250000),
      ev(0, rms: 250000),
    ]);
    expect(b.trailPoints.last.frac - b.trailPoints.first.frac,
        greaterThan(0.08)); // >1.2 m of travel on 15 m scope
  });
}
