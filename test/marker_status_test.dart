import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/sensor_protocol.dart';

void main() {
  test('MARKER_STATUS parses GPS + baseline, never POSE semantics', () {
    final o = SensorProtocol.parseMarkerStatusJson({
      'type': 'sensor_obs', 'obs': 'MARKER_STATUS', 'sensor': 'marker:drone1',
      'state': 'PERCHED_OR_HOVER', 'baseline_valid': true,
      'lat': 35.0, 'lon': -79.0, 'pos_source': 'gpsd', 'pos_age_s': 0.5,
    });
    expect(o, isNotNull);
    expect(o!.baselineValid, isTrue);
    expect(o.lat, 35.0);
  });
  test('baseline_valid forced false when moving / unknown state', () {
    final o = SensorProtocol.parseMarkerStatusJson({
      'type': 'sensor_obs', 'obs': 'MARKER_STATUS', 'sensor': 'marker:x',
      'state': 'MOVING', 'baseline_valid': true,
    });
    expect(o!.baselineValid, isFalse);
  });
  test('marker announce id', () {
    expect(SensorProtocol.parseMarkerAnnounceId(
        {'type': 'sensor_announce', 'kind': 'marker', 'sensor': 'marker:a'}),
        'marker:a');
    expect(SensorProtocol.parseMarkerAnnounceId(
        {'type': 'sensor_announce', 'kind': 'voxl', 'sensor': 'v'}), isNull);
  });
}
