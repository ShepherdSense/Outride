import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_vision.dart';
import 'package:outride/services/vision_bridge_feed.dart';

String _vision(Map<String, Object?> over) => jsonEncode({
      'type': 'sensor_obs',
      'obs': 'VISION',
      'sensor': 'oak-pro-1',
      'label': 'airplane',
      'confidence': 0.87,
      't': 1796100000,
      'bearing_deg': 137.0,
      'bbox': [0.42, 0.31, 0.48, 0.36],
      'heading_deg': 137.0,
      'model': 'rf-detr-nano',
      ...over,
    });

void main() {
  group('VisionBridgeParser', () {
    test('tracked datagram maps stable id + direction', () {
      final p = VisionBridgeParser();
      final dets = p.feed(_vision({
        'track_id': 3,
        'tracker': 'supervision-bytetrack',
        'track_direction': 'inbound',
        'track_image_heading_deg': 12.0,
        'track_frames': 5,
      }));
      expect(dets, hasLength(1));
      final d = dets.single;
      expect(d.cocoClass, 'airplane');
      expect(d.trackId, 3);
      expect(d.direction, VisionDirection.inbound);
      expect(d.bbox, isNotNull);
      expect(d.bearingDeg, 137.0);
      expect(d.bearingIsCompass, isTrue);
      expect(d.source, 'oak-pro-1');
      expect(p.parseErrors, 0);
    });

    test('untracked datagram parses as before (no track fields)',
        () {
      final p = VisionBridgeParser();
      final d = p.feed(_vision({})).single;
      expect(d.trackId, isNull);
      expect(d.direction, VisionDirection.unknown);
    });

    test('bearing without camera heading is withheld, not narrated',
        () {
      final p = VisionBridgeParser();
      final raw = jsonDecode(_vision({})) as Map<String, dynamic>
        ..remove('heading_deg');
      final d = p.feed(jsonEncode(raw)).single;
      // Unproven frame: no bearing at all, so the narrator cannot
      // invent a right/left offset from a 0..360 value (B3).
      expect(d.bearingDeg, isNull);
      expect(d.cameraHeadingDeg, isNull);
      final spoken = VisionNarrator.describeLatest([d]);
      expect(spoken, contains('airplane'));
      expect(spoken, isNot(contains('right')));
      expect(spoken, isNot(contains('137')));
    });

    test('person parses as withheld class for the service filter',
        () {
      final p = VisionBridgeParser();
      final d = p.feed(_vision({'label': 'person'})).single;
      expect(d.isPerson, isTrue);
    });

    test('non-VISION and malformed datagrams drop safely', () {
      final p = VisionBridgeParser();
      expect(p.feed('{"type":"sensor_obs","obs":"MOTION"}'),
          isEmpty);
      expect(p.feed('not json'), isEmpty);
      expect(p.feed(_vision({'confidence': 2.0})), isEmpty);
      expect(p.parseErrors, greaterThan(0));
    });

    test('invalid bbox drops the box, not the detection', () {
      final p = VisionBridgeParser();
      final d = p.feed(_vision({
        'bbox': [0.9, 0.9, 0.1, 0.1],
      })).single;
      expect(d.bbox, isNull);
      expect(d.cocoClass, 'airplane');
    });

    test('stable track id dedupes in VisionService', () {
      final svc = VisionService();
      final p = VisionBridgeParser();
      for (var i = 0; i < 3; i++) {
        final d = p.feed(_vision({
          'track_id': 3,
          'track_direction': 'lateral',
          't': 1796100000 + i,
        })).single;
        svc.ingestForTest(d);
      }
      final latest = svc.latestDetectionsAt(
          DateTime.fromMillisecondsSinceEpoch(1796100002000));
      expect(latest, hasLength(1));
      expect(latest.single.trackId, 3);
      svc.dispose();
    });
  });
}
