import 'package:flutter_test/flutter_test.dart';
import 'package:outride/models/fetch_event.dart';
import 'package:outride/screens/fetch_radar.dart';
import 'package:outride/services/fetch_driver.dart';
import 'package:outride/services/wmm_declination.dart';

void main() {
  final now = DateTime.now();
  test('WMM2025 NOAA test points', () {
    expect(wmmDeclinationDeg(80, 0, DateTime.utc(2025)), closeTo(1.28, 0.05));
    expect(wmmDeclinationDeg(0, 120, DateTime.utc(2025)), closeTo(-0.16, 0.05));
    expect(
        wmmDeclinationDeg(-80, -120, DateTime.utc(2025)), closeTo(68.78, 0.05));
    expect(wmmDeclinationDeg(35, -79, DateTime.utc(2031)), isNull);
  });
  test('live compass auto-rotates, accel does not invalidate', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(
        receivedAt: now,
        headingTrueDeg: 0,
        compassQuality: .9,
        magFieldUt: 48));
    expect(fetchRadarFacingDeg(d, now), 0);
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(Duration(seconds: 1)),
        headingTrueDeg: 180,
        accelTrip: true,
        compassQuality: .9, magFieldUt: 48));
    d.ingestForTest(FetchEvent(
        receivedAt: now.add(Duration(seconds: 2)),
        headingTrueDeg: 180,
        compassQuality: .9, magFieldUt: 48));
    expect(fetchRadarFacingDeg(d, now.add(Duration(seconds: 2))),
        closeTo(180, 20));
    expect(fetchRadarFacingLabel(d, now.add(Duration(seconds: 2))),
        contains('ball compass LIVE'));
    expect(fetchRadarFacingDeg(d, now.add(Duration(seconds: 60))), isNull);
  });
  test('magnetic + GPS converts via WMM to true', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(
        receivedAt: DateTime.utc(2026, 6, 1),
        headingMagDeg: 98,
        compassQuality: .9,
        magFieldUt: 48,
        gpsFix: true,
        lat: 35.05,
        lon: -78.88));
    expect(
        d.compassTrueDeg,
        closeTo(
            98 + wmmDeclinationDeg(35.05, -78.88, DateTime.utc(2026, 6, 1))!,
            0.01));
  });
  test('magnetic alone, bad field, low quality never orient', () {
    final d = FetchDriver();
    d.ingestForTest(FetchEvent(
        receivedAt: now,
        headingMagDeg: 98,
        compassQuality: .9,
        magFieldUt: 48));
    expect(d.compassTrueDeg, isNull);
    d.ingestForTest(FetchEvent(
        receivedAt: now,
        headingTrueDeg: 90,
        compassQuality: .1,
        magFieldUt: 48));
    expect(d.compassTrueDeg, isNull);
  });
  test('wire parse compass fields', () {
    final e = FetchEvent.tryParseJson({
      'event': 'FUSED',
      'heading_mag_deg': 98,
      'declination_deg': -8,
      'compass_quality': .8,
      'mag_field_ut': 47
    })!;
    expect(e.headingMagDeg, 98);
    expect(e.declinationDeg, -8);
  });
}
