/// EUD camera sensor tests (Dec 15 2026): wire protocol,
/// person boundary, hub discovery, producer controller.
/// The Android service itself is unverified on a real EUD;
/// these tests pin the Dart spec it mirrors.
library;

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_vision.dart';
import 'package:outride/services/eud_camera_controller.dart';
import 'package:outride/services/eud_camera_feed.dart';
import 'package:outride/services/eud_camera_protocol.dart';
import 'package:outride/services/sensor_protocol.dart';
import 'package:outride/services/vision_bridge_feed.dart';

void main() {
  final at = DateTime.fromMillisecondsSinceEpoch(1796100000000, isUtc: true);
  const box = VisionBBox(xmin: 0.6, ymin: 0.3, xmax: 0.8, ymax: 0.6);

  group('class map + person boundary', () {
    test('ML Kit coarse classes map to wire labels', () {
      expect(eudWireLabel('Home good'), 'home_good');
      expect(eudWireLabel(' plant '), 'plant');
      expect(eudWireLabel('FASHION_GOOD'), 'fashion_good');
    });

    test('person and unknown classes never leave the device', () {
      expect(eudWireLabel('person'), isNull);
      expect(eudWireLabel(' Person '), isNull);
      expect(eudWireLabel('car'), isNull); // ML Kit has no car class
      expect(eudWireLabel(''), isNull);
    });

    test('filter drops person/low-confidence, keeps motion', () {
      final out = eudFilterSightings(const [
        EudSighting(label: 'person', confidence: 0.99),
        EudSighting(label: 'home_good', confidence: 0.4),
        EudSighting(label: 'home_good', confidence: 0.9, bbox: box),
        EudSighting(label: 'motion', confidence: 0.6, motionOnly: true),
        EudSighting(label: 'car', confidence: 0.9),
      ]);
      expect(out.map((s) => s.label), ['home_good', 'motion']);
    });
  });

  group('datagram builders feed the real hub parsers', () {
    test('announce parses as EUD device + vision camera', () {
      final j = eudAnnounceJson(
        sensorId: 'eud:abc123',
        deviceName: 'Pixel (EUD)',
        streamUrl: 'http://192.168.1.50:49163/stream',
        hfovDeg: 69,
        headingDeg: 137,
        batteryPct: 82,
        thermal: 'none',
        at: at,
      );
      final dev = parseEudAnnounceJson(j, receivedAt: at);
      expect(dev, isNotNull);
      expect(dev!.streamUrl, 'http://192.168.1.50:49163/stream');
      expect(dev.batteryPct, 82);
      final state = parseVisionCameraAnnounceJson(j, receivedAt: at);
      expect(state, isNotNull);
      expect(state!.camera.kind, 'eud');
      expect(state.camera.streamUrl, 'http://192.168.1.50:49163/stream');
      expect(state.headingDeg, 137);
    });

    test('announce stream URL shape is enforced (SSRF guard)', () {
      Map<String, dynamic> withUrl(String url) => eudAnnounceJson(
            sensorId: 'eud:abc123',
            deviceName: 'Pixel (EUD)',
            streamUrl: url,
            at: at,
          );
      expect(
          parseEudAnnounceJson(withUrl('http://192.168.1.50:8080/stream'),
                  receivedAt: at)!
              .streamUrl,
          isNull);
      expect(
          parseEudAnnounceJson(withUrl('http://192.168.1.50:49163/admin'),
                  receivedAt: at)!
              .streamUrl,
          isNull);
      expect(
          parseEudAnnounceJson(withUrl('https://192.168.1.50:49163/stream'),
                  receivedAt: at)!
              .streamUrl,
          isNull);
    });

    test('VISION sighting parses through VisionBridgeParser', () {
      final j = eudVisionJson(
        sensorId: 'eud:abc123',
        sighting: const EudSighting(
            label: 'home_good', confidence: 0.9, bbox: box, trackId: 3),
        hfovDeg: 69,
        headingDeg: 137,
        at: at,
      );
      final dets = VisionBridgeParser().feed(jsonEncode(j));
      expect(dets, hasLength(1));
      expect(dets.single.cocoClass, 'home_good');
      expect(dets.single.bearingIsCompass, isTrue);
      // box centre 0.7 -> +13.8 deg off axis -> 150.8 compass
      expect(dets.single.bearingDeg, closeTo(150.8, 0.1));
      expect(dets.single.rangeMm, isNull); // never fabricated
    });

    test('VISION without heading claims no compass bearing', () {
      final j = eudVisionJson(
        sensorId: 'eud:abc123',
        sighting: const EudSighting(label: 'plant', confidence: 0.8, bbox: box),
        hfovDeg: 69,
        at: at,
      );
      expect(j.containsKey('bearing_deg'), isFalse);
      final dets = VisionBridgeParser().feed(jsonEncode(j));
      expect(dets.single.bearingDeg, isNull);
      expect(dets.single.bbox, isNotNull);
    });

    test('DETECT sighting parses through SensorProtocol, no range', () {
      final j = eudDetectJson(
        sensorId: 'eud:abc123',
        sighting: const EudSighting(label: 'food', confidence: 0.85, bbox: box),
        hfovDeg: 69,
        headingDeg: 137,
        lat: 35.0,
        lon: -79.0,
        at: at,
      )!;
      expect(j.containsKey('dist_m'), isFalse);
      final result = SensorProtocol.parseUdpJson(j, receivedAt: at);
      final obs = result.observation;
      expect(obs, isNotNull);
      expect(obs!.detectLabel, 'food');
      expect(obs.bearingDeg, closeTo(150.8, 0.1));
      expect(obs.bearingRelDeg, closeTo(13.8, 0.1));
      expect(obs.distanceM, isNull);
    });

    test('motion-only sighting emits no DETECT class claim', () {
      expect(
          eudDetectJson(
            sensorId: 'eud:abc123',
            sighting: const EudSighting(
                label: 'motion', confidence: 0.6, motionOnly: true),
            at: at,
          ),
          isNull);
    });
  });

  group('hub discovery feed', () {
    test('announce registers device; stale after 60 s', () async {
      var changes = 0;
      final feed = EudCameraFeed(onChanged: () => changes++);
      final j = eudAnnounceJson(
        sensorId: 'eud:abc123',
        deviceName: 'Pixel (EUD)',
        streamUrl: 'http://192.168.1.50:49163/stream',
        at: DateTime.now(),
      );
      feed.datagramForTest(jsonEncode(j));
      expect(feed.devices, hasLength(1));
      expect(feed.available, isTrue);
      expect(changes, 1);
      // Non-EUD traffic passes by silently.
      feed.datagramForTest('{"type":"sensor_obs","obs":"MOTION"}');
      feed.datagramForTest('not json');
      expect(feed.devices, hasLength(1));
      final dev = feed.devices.single;
      expect(dev.isStaleAt(dev.lastAnnounceAt.add(const Duration(seconds: 61))),
          isTrue);
      feed.dispose();
    });

    test('announces forward to vision registry stream', () async {
      final feed = EudCameraFeed();
      final seen = <VisionCameraState>[];
      final sub = feed.cameraAnnounces.listen(seen.add);
      feed.datagramForTest(jsonEncode(eudAnnounceJson(
        sensorId: 'eud:abc123',
        deviceName: 'Pixel (EUD)',
        at: DateTime.now(),
      )));
      await Future<void>.delayed(Duration.zero);
      expect(seen, hasLength(1));
      expect(seen.single.sensorId, 'eud:abc123');
      await sub.cancel();
      feed.dispose();
    });
  });

  group('producer controller', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test('non-Android reports unavailable, never running', () async {
      final c = EudCameraController(isAndroid: false);
      expect(await c.enable(), isFalse);
      expect(c.state, EudProducerState.unavailable);
      expect(c.running, isFalse);
    });

    test('status refresh trusts the service, not Dart state', () async {
      const channel = MethodChannel('test/eud_camera');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'status') {
          return {
            'running': true,
            'streamUrl': 'http://192.168.1.50:49163/stream',
            'batteryPct': 77,
            'thermal': 'light',
          };
        }
        return null;
      });
      final c = EudCameraController(channel: channel, isAndroid: true);
      await c.refreshStatus();
      expect(c.running, isTrue);
      expect(c.batteryPct, 77);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
  });

  test('constraint lines state the Android limits plainly', () {
    final text = eudConstraintLines.join(' ');
    expect(text, contains('while-in-use'));
    expect(text, contains('best-effort'));
    expect(text, contains('privacy indicator'));
    expect(text, contains('corroborate only'));
  });
}
