/// Tests for the VOXL / Modal AI perception feed
/// (voxl_integration_spec.md): protocol verbs, typed events,
/// DETECT corroboration, driver routing + announce, AppState node
/// state, and VIO pose geometry.
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:outride/models/sensor_observation.dart';
import 'package:outride/models/tracking.dart';
import 'package:outride/services/confidence_merger.dart';
import 'package:outride/services/generic_sensor_driver.dart';
import 'package:outride/services/gps_positioning.dart';
import 'package:outride/services/sensor_event.dart';
import 'package:outride/services/sensor_protocol.dart';
import 'package:outride/state/app_state.dart';

TrackEstimate _track({double x = 50, double y = 0}) => TrackEstimate(
      timestamp: DateTime.now(),
      x: x,
      y: y,
      sizeClass: 'M',
      typeGuess: 'test',
      typeConfidence: 0.3,
      linksUsed: 2,
      relation: 'UNKNOWN',
    );

SensorObservation _detect({
  double? bearingDeg = 90,
  double? bearingRelDeg,
  double? distM,
  double confidence = 0.8,
  String label = 'person',
  String sensor = 'voxl2_starling',
}) =>
    SensorObservation(
      type: SensorObsType.detect,
      sensorId: sensor,
      timestamp: DateTime.now(),
      detectLabel: label,
      confidence: confidence,
      bearingDeg: bearingDeg,
      bearingRelDeg: bearingRelDeg,
      distanceM: distM,
      detectCam: 'hires_small_color',
    );

Map<String, dynamic> _detectJson({
  double? bearingDeg = 137.0,
  double? bearingRelDeg = 12.5,
  double? distM,
  double confidence = 0.82,
  String label = 'person',
  double? t,
}) {
  final j = <String, dynamic>{
    'type': 'sensor_obs',
    'obs': 'DETECT',
    'sensor': 'voxl2_starling',
    'label': label,
    'confidence': confidence,
    'cam': 'hires_small_color',
    't': t ?? DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0,
  };
  if (bearingDeg != null) j['bearing_deg'] = bearingDeg;
  if (bearingRelDeg != null) j['bearing_rel_deg'] = bearingRelDeg;
  if (distM != null) j['dist_m'] = distM;
  return j;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('DETECT protocol', () {
    test('UDP parse: full shape', () {
      final r = SensorProtocol.parseUdpJson(_detectJson());
      final o = r.observation;
      expect(o, isNotNull);
      expect(o!.type, SensorObsType.detect);
      expect(o.detectLabel, 'person');
      expect(o.confidence, 0.82);
      expect(o.bearingDeg, 137.0);
      expect(o.bearingRelDeg, 12.5);
      expect(o.distanceM, isNull); // null in v1
      expect(o.detectCam, 'hires_small_color');
    });

    test('UDP parse: missing confidence is dropped (malformed)', () {
      final j = _detectJson()..remove('confidence');
      expect(SensorProtocol.parseUdpJson(j).observation, isNull);
    });

    test('UDP parse + round-trip: untrusted DETECT keeps its flag '
        'and its fields (review fix — DETECT used to drop untrusted)',
        () {
      final j = _detectJson()..['trust'] = 'untrusted';
      final o = SensorProtocol.parseUdpJson(j).observation;
      expect(o, isNotNull);
      expect(o!.untrusted, isTrue);
      expect(o.detectLabel, 'person');
      expect(o.bearingRelDeg, 12.5);
      expect(o.detectCam, 'hires_small_color');
      // Fleet round-trip: serialize and parse again — provenance
      // and DETECT fields must survive.
      final back =
          SensorProtocol.parseUdpJson(SensorProtocol.toUdpJson(o))
              .observation;
      expect(back, isNotNull);
      expect(back!.untrusted, isTrue);
      expect(back.detectLabel, 'person');
      expect(back.bearingRelDeg, 12.5);
      expect(back.detectCam, 'hires_small_color');
      expect(back.bearingDeg, 137.0);
    });

    test('UDP parse: trusted DETECT defaults untrusted false', () {
      final o = SensorProtocol.parseUdpJson(_detectJson()).observation;
      expect(o, isNotNull);
      expect(o!.untrusted, isFalse);
    });

    test('UDP parse: empty label is dropped', () {
      expect(
          SensorProtocol.parseUdpJson(_detectJson(label: '  ')).observation,
          isNull);
    });

    test('UDP parse: dist_m present and valid; negative rejected', () {
      final ok = SensorProtocol.parseUdpJson(_detectJson(distM: 42.0));
      expect(ok.observation?.distanceM, 42.0);
      expect(
          SensorProtocol.parseUdpJson(_detectJson(distM: -1.0)).observation,
          isNull);
    });

    test('UDP parse: label sanitized (control chars stripped, max 48)', () {
      final o = SensorProtocol.parseUdpJson(
              _detectJson(label: 'per\x01son${'x' * 60}'))
          .observation;
      expect(o?.detectLabel, 'person${'x' * 42}');
      expect(o?.detectLabel?.length, 48);
    });

    test('toUdpJson round-trip preserves bearing_rel + cam', () {
      final o = SensorProtocol.parseUdpJson(_detectJson()).observation!;
      final back =
          SensorProtocol.parseUdpJson(SensorProtocol.toUdpJson(o)).observation!;
      expect(back.detectLabel, o.detectLabel);
      expect(back.confidence, o.confidence);
      expect(back.bearingDeg, o.bearingDeg);
      expect(back.bearingRelDeg, o.bearingRelDeg);
      expect(back.detectCam, o.detectCam);
      expect(back.distanceM, isNull);
    });

    test('UART round-trip: DETECT line', () {
      final o = SensorProtocol.parseUdpJson(
              _detectJson(bearingDeg: 137.0, distM: 42.0))
          .observation!;
      final line = SensorProtocol.toLine(o);
      expect(line, 'DETECT voxl2_starling person 0.82 137 42');
      final back = SensorProtocol.parseLine(line).observation!;
      expect(back.type, SensorObsType.detect);
      expect(back.detectLabel, 'person');
      expect(back.confidence, 0.82);
      expect(back.bearingDeg, 137);
      expect(back.distanceM, 42);
    });

    test('isKnownVerb covers the VOXL verbs', () {
      expect(SensorProtocol.isKnownVerb('DETECT'), isTrue);
      expect(SensorProtocol.isKnownVerb('POSE'), isTrue);
      expect(SensorProtocol.isKnownVerb('VOXL_STATUS'), isTrue);
      expect(SensorProtocol.isKnownVerb('BOGUS'), isFalse);
    });
  });

  group('POSE protocol', () {
    Map<String, dynamic> poseJson({
      double quality = 0.85,
      String state = 'OK',
      double? heading,
      double x = 12.4,
    }) {
      final j = <String, dynamic>{
        'type': 'sensor_obs',
        'obs': 'POSE',
        'sensor': 'voxl2_starling',
        'x_m': x,
        'y_m': -3.1,
        'z_m': 8.0,
        'speed_mps': 2.3,
        'quality': quality,
        'state': state,
        't': DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0,
      };
      if (heading != null) j['heading_deg'] = heading;
      return j;
    }

    test('parse: full shape, usable', () {
      final o = SensorProtocol.parseVoxlPoseUdpJson(
              poseJson(heading: 137.0))
          .observation!;
      expect(o.xM, 12.4);
      expect(o.yM, -3.1);
      expect(o.zM, 8.0);
      expect(o.headingDeg, 137.0);
      expect(o.speedMps, 2.3);
      expect(o.quality, 0.85);
      expect(o.state, VoxlVioState.ok);
      expect(o.isUsable, isTrue);
    });

    test('FAILED pose is a VALID parse, never usable', () {
      final o = SensorProtocol.parseVoxlPoseUdpJson(
              poseJson(quality: 0.12, state: 'FAILED'))
          .observation!;
      expect(o.state, VoxlVioState.failed);
      expect(o.isUsable, isFalse);
    });

    test('quality < 0.5 is valid but degraded, never usable', () {
      final o = SensorProtocol.parseVoxlPoseUdpJson(poseJson(quality: 0.4))
          .observation!;
      expect(o.isUsable, isFalse);
    });

    test('missing quality defaults 0.0 (fail-safe); unknown state -> FAILED',
        () {
      final j = poseJson()..remove('quality');
      final o = SensorProtocol.parseVoxlPoseUdpJson(j).observation!;
      expect(o.quality, 0.0);
      expect(o.isUsable, isFalse);
      final u = SensorProtocol.parseVoxlPoseUdpJson(
              poseJson(state: 'WEIRD'))
          .observation!;
      expect(u.state, VoxlVioState.failed);
    });

    test('missing x_m is malformed', () {
      final j = poseJson()..remove('x_m');
      expect(SensorProtocol.parseVoxlPoseUdpJson(j).observation, isNull);
    });

    test('POSE round-trips through SensorEvent', () {
      final o = SensorProtocol.parseVoxlPoseUdpJson(
              poseJson(heading: 137.0))
          .observation!;
      final ev = SensorEvent.voxlPose(o);
      final back = SensorProtocol.parseVoxlPoseUdpJson(ev.toUdpJson())
          .observation!;
      expect(back.xM, o.xM);
      expect(back.headingDeg, o.headingDeg);
      expect(back.state, o.state);
      expect(back.quality, o.quality);
    });
  });

  group('VOXL_STATUS + sensor_announce protocol', () {
    test('STATUS parse: full + minimal shapes', () {
      final full = SensorProtocol.parseVoxlStatusUdpJson({
        'type': 'sensor_obs',
        'obs': 'VOXL_STATUS',
        'sensor': 'voxl2_starling',
        'cameras': ['hires_small_color'],
        'tflite_running': true,
        'model': 'yolov11n',
        'sdk': '1.8.1',
        't': DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0,
      }).observation!;
      expect(full.cameras, ['hires_small_color']);
      expect(full.tfliteRunning, isTrue);
      expect(full.model, 'yolov11n');
      expect(full.sdk, '1.8.1');
      final minimal = SensorProtocol.parseVoxlStatusUdpJson({
        'type': 'sensor_obs',
        'obs': 'VOXL_STATUS',
        'sensor': 'voxl2_starling',
      }).observation!;
      expect(minimal.cameras, isEmpty);
      expect(minimal.tfliteRunning, isFalse);
      expect(minimal.model, isNull);
    });

    test('STATUS round-trips through SensorEvent', () {
      final o = VoxlStatusObservation(
        sensorId: 'voxl2_starling',
        timestamp: _fixedTs,
        cameras: ['hires_small_color'],
        tfliteRunning: true,
        model: 'yolov11n',
        sdk: '1.8.1',
      );
      final back = SensorProtocol.parseVoxlStatusUdpJson(
              SensorEvent.voxlStatus(o).toUdpJson())
          .observation!;
      expect(back.cameras, o.cameras);
      expect(back.tfliteRunning, isTrue);
      expect(back.model, 'yolov11n');
    });

    test('announce parse: valid, wrong kind, wrong type, no sensor', () {
      final ok = SensorProtocol.parseVoxlAnnounceJson({
        'type': 'sensor_announce',
        'kind': 'voxl',
        'sensor': 'voxl2_starling',
        'model': 'Starling 2 Max',
        'cameras': ['hires_small_color'],
        'sdk': '1.8.1',
      });
      expect(ok, isNotNull);
      expect(ok!.sensorId, 'voxl2_starling');
      expect(ok.model, 'Starling 2 Max');
      expect(
          SensorProtocol.parseVoxlAnnounceJson({
            'type': 'sensor_announce',
            'kind': 'other',
            'sensor': 'x',
          }),
          isNull);
      expect(
          SensorProtocol.parseVoxlAnnounceJson({
            'type': 'sensor_obs',
            'kind': 'voxl',
            'sensor': 'x',
          }),
          isNull);
      expect(
          SensorProtocol.parseVoxlAnnounceJson({
            'type': 'sensor_announce',
            'kind': 'voxl',
          }),
          isNull);
    });
  });

  group('SensorEvent VOXL variants', () {
    test('parseEvent dispatches DETECT / POSE / VOXL_STATUS', () {
      final d = SensorEvent.parseEvent(_detectJson());
      expect(d, isA<SensorEventOk>());
      d.when(
        ok: (e) => expect(e, isA<SensorDetectEvent>()),
        malformed: (_) => fail('expected ok'),
        ignored: () => fail('expected ok'),
      );
      final p = SensorEvent.parseEvent({
        'type': 'sensor_obs',
        'obs': 'POSE',
        'sensor': 'voxl2_starling',
        'x_m': 1.0,
        'y_m': 2.0,
        'z_m': 3.0,
        'quality': 0.9,
        'state': 'OK',
      });
      p.when(
        ok: (e) => expect(e, isA<SensorVoxlPoseEvent>()),
        malformed: (_) => fail('expected ok'),
        ignored: () => fail('expected ok'),
      );
      final s = SensorEvent.parseEvent({
        'type': 'sensor_obs',
        'obs': 'VOXL_STATUS',
        'sensor': 'voxl2_starling',
      });
      s.when(
        ok: (e) => expect(e, isA<SensorVoxlStatusEvent>()),
        malformed: (_) => fail('expected ok'),
        ignored: () => fail('expected ok'),
      );
    });

    test('malformed DETECT (no confidence) counts malformed', () {
      final j = _detectJson()..remove('confidence');
      final r = SensorEvent.parseEvent(j);
      expect(r, isA<SensorEventMalformed>());
    });

    test('DETECT toUdpJson round-trips through parseEvent', () {
      final o = SensorProtocol.parseUdpJson(_detectJson()).observation!;
      final ev = SensorEvent.fromObservation(o);
      expect(ev, isA<SensorDetectEvent>());
      final back = SensorEvent.parseEvent(ev.toUdpJson());
      back.when(
        ok: (e) => e.when(
          detect: (d) {
            expect(d.detectLabel, 'person');
            expect(d.bearingRelDeg, 12.5);
            expect(d.detectCam, 'hires_small_color');
          },
          range: (_) => fail('wrong variant'),
          bearing: (_) => fail('wrong variant'),
          spectrum: (_) => fail('wrong variant'),
          binary: (_) => fail('wrong variant'),
          energy: (_) => fail('wrong variant'),
          motion: (_) => fail('wrong variant'),
          csi: (_) => fail('wrong variant'),
          wind: (_) => fail('wrong variant'),
          voxlPose: (_) => fail('wrong variant'),
          voxlStatus: (_) => fail('wrong variant'),
        ),
        malformed: (_) => fail('expected ok'),
        ignored: () => fail('expected ok'),
      );
    });
  });

  group('DETECT corroboration', () {
    // Track at (50, 0) from the sensor at (0, 0): track bearing 90°.
    test('aligned: boost scaled by confidence, max ~0.15', () {
      final c = _detect().corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(c.boost, closeTo(0.12, 1e-9)); // (0.05 + 0.10*1) * 0.8
      expect(c.quality, 1.0);
      // Source-named since EUD cameras emit DETECT too.
      expect(c.note, contains('DETECT MODEL ('));
      expect(c.note, contains('): person'));
      expect(c.note, contains('hires_small_color'));
    });

    test('misaligned: silence, never negative', () {
      final c = _detect(bearingDeg: 180)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(c.boost, 0);
      expect(c.quality, 0);
    });

    test('at the 25° gate edge the boost is minimal but non-negative', () {
      final c = _detect(bearingDeg: 115)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(c.boost, closeTo(0.04, 1e-9)); // (0.05 + 0) * 0.8
      expect(c.quality, 0);
      final over = _detect(bearingDeg: 116)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(over.boost, 0);
    });

    test('no bearing at all: silence', () {
      final c = _detect(bearingDeg: null, bearingRelDeg: null)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(c.boost, 0);
    });

    test('nose-relative bearing resolves via caller heading', () {
      final aligned = _detect(bearingDeg: null, bearingRelDeg: 90.0)
          .corroborationFor(_track(),
              sensorX: 0, sensorY: 0, sensorHeadingDeg: 0);
      expect(aligned.boost, greaterThan(0));
      final noHeading = _detect(bearingDeg: null, bearingRelDeg: 90.0)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(noHeading.boost, 0);
    });

    test('RANGE gate applies only when dist_m is present', () {
      final match = _detect(distM: 50.0)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(match.boost, greaterThan(0));
      final mismatch = _detect(distM: 100.0)
          .corroborationFor(_track(), sensorX: 0, sensorY: 0);
      expect(mismatch.boost, 0);
    });

    test('DETECT never exports to ZMeta (local-only)', () {
      expect(_detect().toZMetaPayload(), isNull);
    });

    test('staleness horizon is 30 s', () {
      expect(stalenessHorizonFor(SensorObsType.detect),
          const Duration(seconds: 30));
    });
  });

  group('VIO pose geometry', () {
    test('fieldOffsetMeters rotates FRD by heading', () {
      final p = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: _fixedTs,
        xM: 10.0,
        yM: 0.0,
        zM: 0.0,
        quality: 0.9,
        state: VoxlVioState.ok,
      );
      // Heading 0 (north): forward maps to north.
      var off = p.fieldOffsetMeters(0);
      expect(off.x, closeTo(0.0, 1e-9));
      expect(off.y, closeTo(10.0, 1e-9));
      // Heading 90 (east): forward maps to east.
      off = p.fieldOffsetMeters(90);
      expect(off.x, closeTo(10.0, 1e-9));
      expect(off.y, closeTo(0.0, 1e-9));
      // Heading 90 with a right offset: right maps to south.
      final p2 = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: _fixedTs,
        xM: 10.0,
        yM: 5.0,
        zM: 0.0,
        quality: 0.9,
        state: VoxlVioState.ok,
      );
      off = p2.fieldOffsetMeters(90);
      expect(off.x, closeTo(10.0, 1e-9));
      expect(off.y, closeTo(-5.0, 1e-9));
    });

    test('isStaleAt follows the 30 s horizon', () {
      final p = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: _fixedTs,
        xM: 0.0,
        yM: 0.0,
        zM: 0.0,
        quality: 0.9,
        state: VoxlVioState.ok,
      );
      expect(p.isStaleAt(_fixedTs.add(const Duration(seconds: 29))),
          isFalse);
      expect(
          p.isStaleAt(_fixedTs.add(const Duration(seconds: 31))), isTrue);
    });
  });

  group('GenericSensorDriver VOXL routing', () {
    test('announce registers; other kinds ignored; malformed dropped silently',
        () {
      final d = GenericSensorDriver();
      final t = DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0;
      d.datagramForTest(jsonEncode({
        'type': 'sensor_announce',
        'kind': 'voxl',
        'sensor': 'voxl2_starling',
        'model': 'Starling 2 Max',
        'cameras': ['hires_small_color'],
        'sdk': '1.8.1',
        't': t,
      }));
      expect(d.latestVoxlAnnounces().keys, ['voxl2_starling']);
      expect(d.latestVoxlAnnounces()['voxl2_starling']?.model,
          'Starling 2 Max');
      expect(d.malformedCount, 0);
      // Other kinds are ignored, not malformed.
      d.datagramForTest(jsonEncode(
          {'type': 'sensor_announce', 'kind': 'other', 'sensor': 'x'}));
      expect(d.latestVoxlAnnounces().keys, ['voxl2_starling']);
      expect(d.malformedCount, 0);
      // Malformed announce (no sensor) is dropped silently.
      d.datagramForTest(
          jsonEncode({'type': 'sensor_announce', 'kind': 'voxl'}));
      expect(d.latestVoxlAnnounces().keys, ['voxl2_starling']);
      expect(d.malformedCount, 0);
    });

    test('DETECT / POSE / STATUS ingest + live filtering', () {
      final d = GenericSensorDriver();
      final now = DateTime.now();
      final t = now.toUtc().millisecondsSinceEpoch / 1000.0;
      d.datagramForTest(jsonEncode(_detectJson(t: t)));
      expect(d.ingestedCount, 1);
      expect(d.observationsSince(now.subtract(const Duration(seconds: 5))),
          hasLength(1));
      expect(d.latestPerSensor()['voxl2_starling']?.type,
          SensorObsType.detect);
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'POSE',
        'sensor': 'voxl2_starling',
        'x_m': 12.4,
        'y_m': -3.1,
        'z_m': 8.0,
        'heading_deg': 137.0,
        'quality': 0.85,
        'state': 'OK',
        't': t,
      }));
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'VOXL_STATUS',
        'sensor': 'voxl2_starling',
        'cameras': ['hires_small_color'],
        'tflite_running': true,
        'model': 'yolov11n',
        'sdk': '1.8.1',
        't': t,
      }));
      expect(d.latestVoxlPose()['voxl2_starling']?.isUsable, isTrue);
      expect(d.latestVoxlStatus()['voxl2_starling']?.tfliteRunning, isTrue);
      expect(d.liveVoxlPoseObservations(now), hasLength(1));
      expect(
          d.liveVoxlPoseObservations(now.add(const Duration(seconds: 60))),
          isEmpty);
      // Test hooks.
      d.ingestVoxlPoseForTest(VoxlPoseObservation(
        sensorId: 'hook_pose',
        timestamp: now,
        xM: 1.0,
        yM: 2.0,
        zM: 3.0,
        quality: 0.9,
        state: VoxlVioState.ok,
      ));
      d.ingestVoxlStatusForTest(VoxlStatusObservation(
        sensorId: 'hook_status',
        timestamp: now,
        tfliteRunning: true,
      ));
      d.announceForTest(VoxlAnnounceObservation(
        sensorId: 'hook_announce',
        timestamp: _fixedTs,
      ));
      expect(d.latestVoxlPose().keys, contains('hook_pose'));
      expect(d.latestVoxlStatus().keys, contains('hook_status'));
      expect(d.latestVoxlAnnounces().keys, contains('hook_announce'));
    });

    test('malformed known verb still counts; unknown verb ignored', () {
      final d = GenericSensorDriver();
      d.datagramForTest(jsonEncode(_detectJson()..remove('confidence')));
      expect(d.malformedCount, 1);
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'BOGUS',
        'sensor': 'x',
      }));
      expect(d.malformedCount, 1);
    });
  });

  group('AppState VOXL node state', () {
    test('driver collection builds nodes + bounded detections', () async {
      final state = AppState();
      addTearDown(state.dispose);
      final d = GenericSensorDriver();
      final now = DateTime.now();
      final t = now.toUtc().millisecondsSinceEpoch / 1000.0;
      d.datagramForTest(jsonEncode({
        'type': 'sensor_announce',
        'kind': 'voxl',
        'sensor': 'voxl2_starling',
        'model': 'Starling 2 Max',
        'cameras': ['hires_small_color'],
        'sdk': '1.8.1',
        't': t,
      }));
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'POSE',
        'sensor': 'voxl2_starling',
        'x_m': 12.4,
        'y_m': -3.1,
        'z_m': 8.0,
        'heading_deg': 137.0,
        'quality': 0.85,
        'state': 'OK',
        't': t,
      }));
      d.datagramForTest(jsonEncode({
        'type': 'sensor_obs',
        'obs': 'VOXL_STATUS',
        'sensor': 'voxl2_starling',
        'cameras': ['hires_small_color'],
        'tflite_running': true,
        'model': 'yolov11n',
        'sdk': '1.8.1',
        't': t,
      }));
      d.datagramForTest(jsonEncode(_detectJson(t: t)));
      state.collectSensorObservationsForTest(d);

      final node = state.voxlNodes['voxl2_starling']!;
      expect(node.lastAnnounce?.model, 'Starling 2 Max');
      expect(node.latestPose?.isUsable, isTrue);
      expect(node.latestStatus?.tfliteRunning, isTrue);
      expect(node.detectionCount, 1);
      expect(node.lastDetectAt, isNotNull);
      expect(state.latestVoxlDetections, hasLength(1));
      expect(state.voxlStatusAt(now), VoxlNodeStatus.connected);
      expect(state.voxlStatusAt(now.add(const Duration(seconds: 60))),
          VoxlNodeStatus.standby);
    });

    test('DETECT without announce still registers the node', () {
      final state = AppState();
      addTearDown(state.dispose);
      final d = GenericSensorDriver();
      d.datagramForTest(jsonEncode(_detectJson()));
      state.collectSensorObservationsForTest(d);
      expect(state.voxlNodes.keys, ['voxl2_starling']);
      expect(state.voxlNodes['voxl2_starling']!.lastAnnounce, isNull);
      expect(state.voxlStatusAt(DateTime.now()), VoxlNodeStatus.connected);
    });

    test('latest detections bounded at 20, newest first', () {
      final state = AppState();
      addTearDown(state.dispose);
      final d = GenericSensorDriver();
      final base = DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0;
      for (var i = 0; i < 25; i++) {
        d.datagramForTest(jsonEncode(
            _detectJson(label: 'label-$i', t: base + i)));
      }
      state.collectSensorObservationsForTest(d);
      expect(state.latestVoxlDetections, hasLength(20));
      expect(state.latestVoxlDetections.first.detectLabel, 'label-24');
      expect(state.latestVoxlDetections.last.detectLabel, 'label-5');
      expect(state.voxlNodes['voxl2_starling']!.detectionCount, 25);
    });

    test('VoxlNodeState status + usable-pose rules', () {
      final now = DateTime.utc(2026, 12, 1, 12);
      final n = VoxlNodeState(sensorId: 'voxl2_starling');
      expect(n.statusAt(now), VoxlNodeStatus.off);
      expect(n.usablePoseAt(now), isNull);
      n.lastAnnounce = VoxlAnnounceObservation(
          sensorId: 'voxl2_starling', timestamp: now);
      expect(n.statusAt(now), VoxlNodeStatus.connected);
      expect(n.statusAt(now.add(const Duration(seconds: 31))),
          VoxlNodeStatus.standby);
      // FAILED pose: stored, never usable.
      n.latestPose = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: now,
        xM: 1.0,
        yM: 2.0,
        zM: 3.0,
        quality: 0.9,
        state: VoxlVioState.failed,
      );
      expect(n.usablePoseAt(now), isNull);
      // OK but low quality: never usable.
      n.latestPose = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: now,
        xM: 1.0,
        yM: 2.0,
        zM: 3.0,
        quality: 0.4,
        state: VoxlVioState.ok,
      );
      expect(n.usablePoseAt(now), isNull);
      // OK, good quality, fresh: usable.
      n.latestPose = VoxlPoseObservation(
        sensorId: 'voxl2_starling',
        timestamp: now,
        xM: 1.0,
        yM: 2.0,
        zM: 3.0,
        quality: 0.9,
        state: VoxlVioState.ok,
      );
      expect(n.usablePoseAt(now), isNotNull);
      // Same pose, stale: not usable.
      expect(n.usablePoseAt(now.add(const Duration(seconds: 31))),
          isNull);
    });
  });

  group('AppState VOXL corroboration end-to-end (spec §7.5)', () {
    // Track at (50, 0) from the GPS origin; the VOXL node sits at
    // the origin (usable pose xM/yM 0, heading 0) per the v1 anchor
    // assumption — the drone launched from the operator's position.
    AppState stateWithNode({
      required DateTime now,
      VoxlPoseObservation? pose,
    }) {
      final state = AppState();
      addTearDown(state.dispose);
      state.gpsOrigin = GpsOrigin(lat: 35.0, lon: -79.0);
      state.attachDriverForTest(GenericSensorDriver());
      state.markSensorPollForTest(now);
      final node = VoxlNodeState(sensorId: 'voxl2_starling');
      if (pose != null) node.latestPose = pose;
      state.voxlNodes['voxl2_starling'] = node;
      return state;
    }

    VoxlPoseObservation usablePose(DateTime ts, {double? heading}) =>
        VoxlPoseObservation(
          sensorId: 'voxl2_starling',
          timestamp: ts,
          xM: 0.0,
          yM: 0.0,
          zM: 0.0,
          headingDeg: heading,
          quality: 0.9,
          state: VoxlVioState.ok,
        );

    test('aligned DETECT + usable pose boosts the track', () {
      final base = DateTime.now();
      final now = base.add(const Duration(seconds: 1));
      final state = stateWithNode(
          now: now, pose: usablePose(base, heading: 0));
      // DETECT with an absolute bearing (90° = east) that aligns
      // with the track at (50, 0) from the node at the origin.
      state.sensorObservations.add(SensorObservation(
        type: SensorObsType.detect,
        sensorId: 'voxl2_starling',
        timestamp: base,
        detectLabel: 'person',
        confidence: 0.8,
        bearingDeg: 90,
        detectCam: 'hires_small_color',
      ));
      final merged = state.mergeTrackConfidenceForTest(now, _track());
      expect(merged.upgrade, greaterThan(0));
      expect(merged.applied.map((c) => c.sensorId),
          contains('voxl2_starling'));
      expect(merged.displayed, greaterThan(merged.base));
    });

    test('DETECT with no pose contributes zero (silence, never a penalty)',
        () {
      final base = DateTime.now();
      final now = base.add(const Duration(seconds: 1));
      final state = stateWithNode(now: now);
      state.sensorObservations.add(_detect());
      final merged = state.mergeTrackConfidenceForTest(now, _track());
      expect(merged.upgrade, 0);
      expect(merged.applied, isEmpty);
      expect(merged.displayed, merged.base);
    });

    test('usable pose WITHOUT a heading yields no geometry', () {
      // The pose is usable (OK, quality 0.9, fresh) but carries no
      // heading, so its FRD offsets cannot be rotated into the
      // field frame — the app treats a null heading as "no absolute
      // bearing / no geometry", and the DETECT contributes zero.
      final base = DateTime.now();
      final now = base.add(const Duration(seconds: 1));
      final state = stateWithNode(
          now: now, pose: usablePose(base, heading: null));
      state.sensorObservations.add(SensorObservation(
        type: SensorObsType.detect,
        sensorId: 'voxl2_starling',
        timestamp: base,
        detectLabel: 'person',
        confidence: 0.8,
        bearingDeg: 90,
        detectCam: 'hires_small_color',
      ));
      final merged = state.mergeTrackConfidenceForTest(now, _track());
      expect(merged.upgrade, 0);
      expect(merged.applied, isEmpty);
    });

    test('lat/lon DETECT takes its heading from the usable pose', () {
      // The DETECT carries the node's lat/lon (position from
      // lat/lon) with a nose-relative bearing only; the heading
      // comes from the usable pose, so the bearing resolves and
      // the track is boosted.
      final base = DateTime.now();
      final now = base.add(const Duration(seconds: 1));
      final state = stateWithNode(
          now: now, pose: usablePose(base, heading: 0));
      state.sensorObservations.add(SensorObservation(
        type: SensorObsType.detect,
        sensorId: 'voxl2_starling',
        timestamp: base,
        detectLabel: 'person',
        confidence: 0.8,
        bearingRelDeg: 90,
        detectCam: 'hires_small_color',
        sensorLat: 35.0,
        sensorLon: -79.0,
      ));
      final merged = state.mergeTrackConfidenceForTest(now, _track());
      expect(merged.upgrade, greaterThan(0));
      expect(merged.applied.map((c) => c.sensorId),
          contains('voxl2_starling'));
    });
  });

  group('VOXL map caps under distinct-id storms', () {
    test('driver: 300 distinct announces stay bounded at 200', () {
      final d = GenericSensorDriver();
      final base = DateTime.utc(2026, 12, 1, 12);
      for (var i = 0; i < 300; i++) {
        d.announceForTest(VoxlAnnounceObservation(
          sensorId: 'voxl-$i',
          timestamp: base.add(Duration(seconds: i)),
        ));
      }
      final announces = d.latestVoxlAnnounces();
      expect(announces.length, 200);
      expect(announces.keys, contains('voxl-299'));
      expect(announces.keys, isNot(contains('voxl-0')));
    });

    test('driver: 300 distinct poses / statuses stay bounded at 200',
        () {
      final d = GenericSensorDriver();
      final base = DateTime.utc(2026, 12, 1, 12);
      for (var i = 0; i < 300; i++) {
        d.ingestVoxlPoseForTest(VoxlPoseObservation(
          sensorId: 'voxl-$i',
          timestamp: base.add(Duration(seconds: i)),
          xM: 0.0,
          yM: 0.0,
          zM: 0.0,
          quality: 0.9,
          state: VoxlVioState.ok,
        ));
        d.ingestVoxlStatusForTest(VoxlStatusObservation(
          sensorId: 'voxl-$i',
          timestamp: base.add(Duration(seconds: i)),
          tfliteRunning: true,
        ));
      }
      expect(d.latestVoxlPose().length, 200);
      expect(d.latestVoxlStatus().length, 200);
      expect(d.latestVoxlPose().keys, contains('voxl-299'));
      expect(d.latestVoxlPose().keys, isNot(contains('voxl-0')));
    });

    test('AppState: 300 distinct DETECT sensors stay bounded at 200',
        () {
      final state = AppState();
      addTearDown(state.dispose);
      final d = GenericSensorDriver();
      final base = DateTime.now().toUtc().millisecondsSinceEpoch / 1000.0;
      for (var i = 0; i < 300; i++) {
        d.datagramForTest(jsonEncode({
          'type': 'sensor_obs',
          'obs': 'DETECT',
          'sensor': 'voxl-$i',
          'label': 'person',
          'confidence': 0.9,
          'bearing_deg': 90.0,
          'cam': 'hires_small_color',
          't': base + i,
        }));
      }
      state.collectSensorObservationsForTest(d);
      expect(state.voxlNodes.length, 200);
      expect(state.voxlNodes.keys, contains('voxl-299'));
      expect(state.voxlNodes.keys, isNot(contains('voxl-0')));
    });
  });
}

final DateTime _fixedTs = DateTime.utc(2026, 12, 1, 12);
