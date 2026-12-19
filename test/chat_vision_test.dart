/// Vision layer tests: bearing/heading math, the range-null rule,
/// the person-class filter (dropped everywhere), motion gating,
/// the OAK bridge parser against canned oak_bridge.py-format
/// datagrams, and the unavailable-feed fallbacks.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_harness.dart';
import 'package:outride/services/chat_harness_app.dart';
import 'package:outride/services/chat_vision.dart';
import 'package:outride/services/oak_bridge_feed.dart';
import 'package:outride/services/uvc_camera_feed.dart';
import 'package:outride/state/app_state.dart';

VisionDetection _det({
  String cls = 'airplane',
  double conf = 0.8,
  VisionBBox? bbox,
  double? bearingDeg,
  bool compass = false,
  VisionDirection direction = VisionDirection.unknown,
  int? rangeMm,
  String source = 'test',
  DateTime? timestamp,
  int? trackId,
  String? model,
  bool simulated = false,
  double? cameraHeadingDeg,
}) =>
    VisionDetection(
      cocoClass: cls,
      confidence: conf,
      bbox: bbox,
      bearingDeg: bearingDeg,
      bearingIsCompass: compass,
      direction: direction,
      rangeMm: rangeMm,
      source: source,
      timestamp: timestamp ?? DateTime.now(),
      trackId: trackId,
      model: model,
      simulated: simulated,
      cameraHeadingDeg: cameraHeadingDeg,
    );

/// Fixed clock for freshness tests: all announce/detection times
/// are built off this so the 60 s boundary is exact.
final _t0 = DateTime(2026, 12, 10, 12, 0, 0);

VisionCameraState _cam({
  String sensorId = 'oak-pro-1',
  String name = 'Luxonis OAK-D Pro',
  String kind = 'oak',
  String? detectorStatus,
  int detectorErrors = 0,
  DateTime? at,
  double? headingDeg,
}) =>
    VisionCameraState(
      sensorId: sensorId,
      camera: VisionCameraInfo(
        kind: kind,
        name: name,
        hasDepth: kind == 'oak',
        hasOnboardAi: kind == 'oak',
        hfovDeg: kind == 'oak' ? 69.0 : null,
      ),
      headingDeg: headingDeg,
      detectorStatus: detectorStatus,
      detectorErrors: detectorErrors,
      lastAnnounceAt: at ?? _t0,
    );

/// The oak_bridge.py --simulate detection set, as the bridge emits
/// it on UDP 49160: airplane at ~120 m (no RANGE), person at 5 m
/// (RANGE + BEARING), bird at ~40 m (no RANGE).
const _simulateDatagrams = [
  '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:bench-01",'
      '"t":1796100000,"zone":"air","zone_label":"airplane","confidence":0.82}',
  '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:bench-01",'
      '"t":1796100000,"bearing_deg":12.3,"confidence":0.82}',
  '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:bench-01",'
      '"t":1796100001,"zone":"air","zone_label":"person","confidence":0.93}',
  '{"type":"sensor_obs","obs":"RANGE","sensor":"hub:oak-d:bench-01",'
      '"t":1796100001,"dist_m":5.1,"angle_deg":-9.7}',
  '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:bench-01",'
      '"t":1796100001,"bearing_deg":-9.7,"confidence":0.93}',
  '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:bench-01",'
      '"t":1796100002,"zone":"air","zone_label":"bird","confidence":0.61}',
  '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:bench-01",'
      '"t":1796100002,"bearing_deg":-24.5,"confidence":0.61}',
];

void main() {
  group('bearing / heading math', () {
    test('box centre maps to bearing offset by HFOV', () {
      expect(bearingFromBoxCentre(0.5, 69.0), 0.0);
      expect(bearingFromBoxCentre(0.0, 69.0), closeTo(-34.5, 1e-9));
      expect(bearingFromBoxCentre(1.0, 69.0), closeTo(34.5, 1e-9));
      expect(bearingFromBoxCentre(0.75, 69.0), closeTo(17.25, 1e-9));
    });

    test('compass bearing adds heading and normalises', () {
      expect(compassBearingFromBox(0.5, 69.0, 90.0), 90.0);
      expect(compassBearingFromBox(1.0, 69.0, 350.0), closeTo(24.5, 1e-9));
      expect(compassBearingFromBox(0.0, 69.0, 10.0), closeTo(335.5, 1e-9));
    });

    test('spatial bearing matches atan2(x, z) + heading', () {
      expect(bearingFromSpatial(0, 1000, 0), 0.0);
      expect(bearingFromSpatial(1000, 0, 0), 90.0);
      expect(bearingFromSpatial(-1000, 0, 0), 270.0);
      expect(bearingFromSpatial(0, 1000, 45), 45.0);
    });

    test('compass points', () {
      expect(compassPoint(0), 'N');
      expect(compassPoint(12.3), 'NNE');
      expect(compassPoint(90), 'E');
      expect(compassPoint(180), 'S');
      expect(compassPoint(359), 'N');
      expect(compassPoint(-10), 'N');
      expect(compassPoint(-30), 'NNW');
    });
  });

  group('range-null rule', () {
    test('no depth means null range, never invented', () {
      final d = _det();
      expect(d.rangeMm, isNull);
      expect(d.hasRange, isFalse);
    });

    test('depth window is 700..12000 mm', () {
      expect(depthIsValid(700), isTrue);
      expect(depthIsValid(12000), isTrue);
      expect(depthIsValid(699), isFalse);
      expect(depthIsValid(12001), isFalse);
      expect(depthIsValid(0), isFalse);
    });

    test('bridge RANGE outside the window is dropped by the parser', () {
      final parser = OakBridgeParser();
      parser.feed(
          '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:t",'
          '"t":100,"zone":"air","zone_label":"airplane","confidence":0.9}');
      parser.feed(
          '{"type":"sensor_obs","obs":"RANGE","sensor":"hub:oak-d:t",'
          '"t":100,"dist_m":120.0,"angle_deg":5.0}');
      final out = parser.feed(
          '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:t",'
          '"t":100,"bearing_deg":5.0,"confidence":0.9}');
      expect(out, hasLength(1));
      // 120 m is far outside the 12 m stereo window: no range.
      expect(out.single.rangeMm, isNull);
      expect(out.single.bearingDeg, 5.0);
    });

    test('bridge RANGE inside the window is kept, in mm', () {
      final parser = OakBridgeParser();
      parser.feed(
          '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:t",'
          '"t":100,"zone":"air","zone_label":"car","confidence":0.9}');
      parser.feed(
          '{"type":"sensor_obs","obs":"RANGE","sensor":"hub:oak-d:t",'
          '"t":100,"dist_m":5.1,"angle_deg":-9.7}');
      final out = parser.feed(
          '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:t",'
          '"t":100,"bearing_deg":-9.7,"confidence":0.9}');
      expect(out.single.rangeMm, 5100);
    });
    test('relative bearing is signed offset, never compass', () {
      final parser = OakBridgeParser();
      parser.feed(
          '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:oak4-1",'
          '"t":100,"zone":"camera","zone_label":"car","confidence":0.9}');
      final out = parser.feed(
          '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:oak4-1",'
          '"t":100,"bearing_deg":330.0,"bearing_relative":true,'
          '"confidence":0.9}');
      expect(out.single.bearingDeg, -30.0);
      expect(out.single.bearingIsCompass, isFalse);
    });
  });

  group('OAK bridge parser (canned oak_bridge.py --simulate set)', () {
    test('parses the full simulate set: 3 detections, 1 with range', () {
      final parser = OakBridgeParser();
      final out = <VisionDetection>[];
      for (final line in _simulateDatagrams) {
        out.addAll(parser.feed(line));
      }
      expect(out, hasLength(3));
      final plane = out[0];
      expect(plane.cocoClass, 'airplane');
      expect(plane.confidence, 0.82);
      expect(plane.bearingDeg, 12.3);
      expect(plane.bearingIsCompass, isTrue);
      expect(plane.rangeMm, isNull, reason: '120 m: no valid depth');
      expect(plane.bbox, isNull, reason: 'bridge datagrams carry no box');
      final person = out[1];
      expect(person.cocoClass, 'person');
      expect(person.rangeMm, 5100);
      expect(person.bearingDeg, -9.7);
      final bird = out[2];
      expect(bird.cocoClass, 'bird');
      expect(bird.rangeMm, isNull);
      expect(bird.bearingDeg, -24.5);
    });

    test('non-bridge and malformed datagrams are dropped, counted', () {
      final parser = OakBridgeParser();
      expect(parser.feed('not json'), isEmpty);
      expect(parser.feed('{"type":"beacon","calib":false}'), isEmpty);
      expect(
          parser.feed(
              '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:other",'
              '"t":1,"zone_label":"car","confidence":0.5}'),
          isEmpty);
      expect(
          parser.feed(
              '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:t",'
              '"t":1,"zone_label":"car","confidence":1.5}'),
          isEmpty,
          reason: 'confidence out of range is dropped, never half-formed');
      expect(parser.parseErrors, greaterThan(0));
    });

    test('MOTION without a BEARING flushes bearing-less, not dropped', () {
      final parser = OakBridgeParser();
      parser.feed(
          '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:t",'
          '"t":100,"zone":"air","zone_label":"kite","confidence":0.7}');
      final flushed = parser.flushPending();
      expect(flushed, hasLength(1));
      expect(flushed.single.cocoClass, 'kite');
      expect(flushed.single.bearingDeg, isNull);
      expect(flushed.single.rangeMm, isNull);
    });

    test('status payload parses; garbage returns null', () {
      final ok = OakBridgeStatus.tryParse(
          '{"service":"oak-d","instance":"field-1","detections":12,'
          '"last_label":"bird","uptime_s":42.5}');
      expect(ok, isNotNull);
      expect(ok!.instance, 'field-1');
      expect(ok.detections, 12);
      expect(ok.lastLabel, 'bird');
      expect(OakBridgeStatus.tryParse('garbage'), isNull);
      expect(OakBridgeStatus.tryParse('{"service":"other"}'), isNull);
    });
  });

  group('person boundary (hard)', () {
    test('filter drops person in every spelling, keeps the rest', () {
      final dets = [
        _det(cls: 'person'),
        _det(cls: 'Person'),
        _det(cls: ' PERSON '),
        _det(cls: 'airplane'),
        _det(cls: 'bird'),
      ];
      final kept = filterPersonDetections(dets);
      expect(kept.map((d) => d.cocoClass), ['airplane', 'bird']);
      expect(containsWithheldDetection(dets), isTrue);
      expect(containsWithheldDetection(kept), isFalse);
    });

    test('VisionService never stores a person detection', () {
      final service = VisionService();
      service.ingestForTest(_det(cls: 'person', conf: 0.93));
      service.ingestForTest(_det(cls: 'airplane'));
      expect(service.latestDetections.map((d) => d.cocoClass), ['airplane']);
      expect(service.withheldMotionSeen, isTrue);
      expect(service.hasWithheldMotionOnly, isFalse,
          reason: 'a real detection is present, so no withheld-only state');
    });

    test('person-only motion is reported as withheld, never as a class', () {
      final service = VisionService();
      service.ingestForTest(_det(cls: 'person', conf: 0.93));
      expect(service.latestDetections, isEmpty);
      expect(service.hasWithheldMotionOnly, isTrue);
      final line = service.visionSummaryLine();
      expect(line, contains('class withheld'));
      expect(line, isNot(contains('person')));
      expect(service.snapshotDetections(), isEmpty);
    });

    test('narrator never names the withheld class', () {
      expect(
        VisionNarrator.describeLatest(const [], motionOnlyWithheld: true),
        'Motion detected (class withheld).',
      );
      final said = VisionNarrator.describeLatest([
        _det(cls: 'airplane', bearingDeg: 12.0, compass: true),
      ]);
      expect(said, contains('airplane'));
      expect(said, isNot(contains('person')));
    });
  });

  group('direction from bbox movement', () {
    test('growing box is inbound, shrinking is outbound', () {
      final tracker = VisionMotionTracker();
      const box1 = VisionBBox(xmin: 0.4, ymin: 0.4, xmax: 0.5, ymax: 0.5);
      const box2 = VisionBBox(xmin: 0.35, ymin: 0.35, xmax: 0.55, ymax: 0.55);
      const box3 = VisionBBox(xmin: 0.45, ymin: 0.45, xmax: 0.48, ymax: 0.48);
      tracker.update([_det(bbox: box1, trackId: 1)]);
      final inbound = tracker.update([_det(bbox: box2, trackId: 1)]);
      expect(inbound.single.direction, VisionDirection.inbound);
      final outbound = tracker.update([_det(bbox: box3, trackId: 1)]);
      expect(outbound.single.direction, VisionDirection.outbound);
    });

    test('sideways slide with no area change is lateral', () {
      final tracker = VisionMotionTracker();
      const box1 = VisionBBox(xmin: 0.1, ymin: 0.4, xmax: 0.2, ymax: 0.5);
      const box2 = VisionBBox(xmin: 0.3, ymin: 0.4, xmax: 0.4, ymax: 0.5);
      tracker.update([_det(bbox: box1, trackId: 7)]);
      final moved = tracker.update([_det(bbox: box2, trackId: 7)]);
      expect(moved.single.direction, VisionDirection.lateral);
    });

    test('first frame is unknown, never guessed', () {
      final tracker = VisionMotionTracker();
      final out = tracker.update([
        _det(bbox: const VisionBBox(xmin: 0.4, ymin: 0.4, xmax: 0.5, ymax: 0.5)),
      ]);
      expect(out.single.direction, VisionDirection.unknown);
    });
  });

  group('motion gating', () {
    test('unarmed trigger never calls the detector', () async {
      var calls = 0;
      final detector = _CountingDetector(onDetect: () => calls++);
      final trigger = VisionMotionTrigger(detector: detector);
      expect(trigger.isArmed, isFalse);
      final out = await trigger.evaluate(
          VisionFrame(width: 384, height: 384));
      expect(out, isEmpty);
      expect(calls, 0);
    });

    test('armed trigger evaluates once, then respects cooldown', () async {
      var calls = 0;
      final detector = _CountingDetector(onDetect: () => calls++);
      final trigger = VisionMotionTrigger(
        detector: detector,
        cooldown: const Duration(seconds: 60),
      );
      trigger.arm();
      expect(trigger.isArmed, isTrue);
      expect(await trigger.evaluate(VisionFrame(width: 384, height: 384)),
          hasLength(1));
      expect(calls, 1);
      expect(await trigger.evaluate(VisionFrame(width: 384, height: 384)),
          isEmpty,
          reason: 'cooldown suppresses the second evaluate');
      expect(calls, 1);
    });

    test('arming expires after the window', () async {
      final detector = _CountingDetector();
      final trigger = VisionMotionTrigger(
        detector: detector,
        window: const Duration(milliseconds: 1),
      );
      trigger.arm(at: DateTime.now().subtract(const Duration(seconds: 5)));
      expect(trigger.isArmed, isFalse);
      expect(await trigger.evaluate(VisionFrame(width: 384, height: 384)),
          isEmpty);
    });
  });

  group('unavailable fallbacks', () {
    test('UnavailableDetector answers honestly and never throws', () async {
      final d = UnavailableDetector();
      expect(d.available, isFalse);
      expect(d.statusLine, contains('No on-device detector'));
      expect(await d.detect(VisionFrame(width: 384, height: 384)),
          isEmpty);
      expect(d.config.variant, RfDetrVariant.nano);
      expect(d.config.inputSize, 384);
      expect(const RfDetrConfig(variant: RfDetrVariant.small).inputSize, 512);
    });

    test('UnavailableFeed and UnavailableUvcDiscovery degrade cleanly',
        () async {
      final feed = UnavailableFeed(
          feedId: 'oak-bridge', label: 'OAK-D Pro', reason: 'no bridge');
      expect(feed.available, isFalse);
      await feed.start();
      await expectLater(feed.detections, emitsDone);
      await feed.stop();

      const discovery = UnavailableUvcDiscovery();
      expect(discovery.available, isFalse);
      expect(discovery.statusLine, contains('flutter_ffi_uvc'));
      expect(await discovery.discover(), isEmpty);

      final uvc = UvcCameraFeed(
        camera: const UvcCameraInfo(id: 'usb-1', name: 'USB Camera'),
        discovery: const UnavailableUvcDiscovery(),
      );
      expect(uvc.available, isFalse);
      expect(uvc.statusLine, contains('flutter_ffi_uvc'));
      await uvc.start();
      await uvc.stop();
      uvc.dispose();
      // No emitsDone assertion on the UVC stream: it is a broadcast
      // controller that stays open for a later start(), so it never
      // completes — the honest signal is `available == false`.
      // Default discovery is the live one: the camera is listed
      // (available) even though no detector exists yet, so frames
      // are not streamed — see test/chat_uvc_test.dart.
      final listed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: 'usb-1', name: 'USB Camera'),
      );
      expect(listed.available, isTrue);
      expect(listed.statusLine, contains('ready'));
      await listed.start();
      await listed.stop();
      listed.dispose();
    });

    test('OAK bridge feed reports not-connected when the bridge is absent',
        () async {
      final feed = OakBridgeFeed(statusHost: '127.0.0.1', statusPort: 59991);
      expect(feed.available, isFalse);
      expect(feed.statusLine, contains('not connected'));
      expect(await feed.checkStatus(), isNull);
    });
  });

  group('narration', () {
    test('narrates class + direction, never distance', () {
      // Frozen rule (Dec 9, 2026): vision identifies WHAT it is
      // and the DIRECTION it is coming from, never how far away.
      // The bird below carries a valid stereo range (5100 mm) as
      // data — it stays in the snapshot — but the talker never
      // speaks it.
      final said = VisionNarrator.describeLatest([
        _det(
          cls: 'airplane',
          bearingDeg: 12.0,
          compass: true,
          direction: VisionDirection.inbound,
        ),
        _det(cls: 'bird', rangeMm: 5100, direction: VisionDirection.outbound),
      ]);
      expect(said, contains('airplane'));
      expect(said, contains('NNE'));
      expect(said, contains('coming in'));
      expect(said, isNot(contains('m away')));
      expect(said, isNot(contains('5.1')));
      expect(said, contains('moving away'));
    });

    test('nothing in view when empty and no withheld motion', () {
      expect(VisionNarrator.describeLatest(const []),
          'Nothing in view right now.');
    });
  });

  group('chat-surface hook', () {
    test('snapshot carries person-filtered vision detections', () {
      final surface = _FakeVisionSurface();
      final snap = buildChatModelSnapshot(
        surface,
        visionDetections: [
          _det(cls: 'airplane', bearingDeg: 12.0).toJson(),
        ],
      );
      final json = snap.toJson();
      expect(json['vision'], hasLength(1));
      expect((json['vision'] as List).single['class'], 'airplane');
    });

    test('snapshot omits vision when there is nothing to show', () {
      final snap = buildChatModelSnapshot(_FakeVisionSurface());
      expect(snap.toJson().containsKey('vision'), isFalse);
    });

    test('"what do you see" status line includes the vision summary',
        () async {
      final vision = VisionService();
      vision.ingestForTest(_det(
        cls: 'airplane',
        bearingDeg: 12.0,
        compass: true,
        direction: VisionDirection.inbound,
      ));
      final controller = ChatHarnessController(
        surface: _FakeVisionSurface(),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
        vision: vision,
      );
      await controller.init();
      await controller.submit('what do you see');
      final last = controller.messages.last.text;
      expect(last, contains('Vision:'));
      expect(last, contains('airplane'));
      expect(last, contains('coming in'));
      expect(last, isNot(contains('person')));
    });

    test('"what do you see" with no feed says so, without inventing',
        () async {
      final controller = ChatHarnessController(
        surface: _FakeVisionSurface(),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
        vision: VisionService(),
      );
      await controller.init();
      await controller.submit('what do you see');
      final last = controller.messages.last.text;
      expect(last, isNot(contains('Vision:')));
    });
  });

  group('freshness-gated visionConnected (60 s)', () {
    test('fresh announce reads connected', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      expect(vision.visionConnected(now: _t0), isTrue);
      expect(vision.visionEverConnected, isTrue);
    });

    test('60 s boundary: fresh at exactly 60 s, stale at 61 s', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(at: _t0));
      expect(vision.visionConnected(now: _t0.add(const Duration(seconds: 60))),
          isTrue);
      expect(vision.visionConnected(now: _t0.add(const Duration(seconds: 61))),
          isFalse);
      // The latched flag still says it was connected once.
      expect(vision.visionEverConnected, isTrue);
    });

    test('stale announce + recent sighting stays connected (sighting leg)',
        () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(at: _t0));
      vision.ingestForTest(_det(
        source: 'oak-pro-1',
        timestamp: _t0.add(const Duration(seconds: 59)),
      ));
      expect(vision.visionConnected(now: _t0.add(const Duration(seconds: 59))),
          isTrue);
    });

    test('recent sighting alone connects, even with no camera announced',
        () {
      final vision = VisionService();
      vision.ingestForTest(_det(timestamp: _t0));
      expect(vision.visionConnected(now: _t0), isTrue);
      expect(vision.visionEverConnected, isTrue);
    });

    test('nothing ever connected reads disconnected, never latched', () {
      final vision = VisionService();
      expect(vision.visionConnected(now: _t0), isFalse);
      expect(vision.visionEverConnected, isFalse);
      expect(vision.visionIntegrationSummary(now: _t0), isNull);
    });

    test('detections prune at the 60 s boundary, not 30 s', () {
      final vision = VisionService();
      vision.ingestForTest(_det(timestamp: _t0));
      expect(
          vision.latestDetectionsAt(_t0.add(const Duration(seconds: 59))),
          hasLength(1));
      expect(
          vision.latestDetectionsAt(_t0.add(const Duration(seconds: 60))),
          hasLength(1));
      expect(
          vision.latestDetectionsAt(_t0.add(const Duration(seconds: 61))),
          isEmpty);
    });

    test('gone-quiet status line, not "live", once the feed dies', () {
      final vision = VisionService();
      vision.attachFeed(_AvailableFeed());
      // Announce 90 s ago relative to now: stale, but seen once.
      vision.noteCameraAnnounceForTest(_cam(
        at: DateTime.now().subtract(const Duration(seconds: 90)),
      ));
      expect(vision.visionConnected(), isFalse);
      expect(vision.visionSummaryLine(), contains('gone quiet'));
    });

    test('withheld (person) motion latches ever-connected, never stored',
        () {
      final vision = VisionService();
      vision.ingestForTest(_det(cls: 'person', timestamp: _t0));
      expect(vision.visionEverConnected, isTrue);
      expect(vision.latestDetectionsAt(_t0), isEmpty);
    });
  });

  group('camera announce parsing (sensor_announce)', () {
    test('full announce with detector health parses', () {
      final a = parseVisionCameraAnnounceJson({
        'type': 'sensor_announce',
        'kind': 'camera',
        'sensor': 'oak-pro-1',
        'camera': {
          'kind': 'oak',
          'name': 'Luxonis OAK-D Pro',
          'has_depth': true,
          'has_onboard_ai': true,
          'hfov_deg': 69.0,
        },
        'heading_deg': 137.0,
        'detector': {'status': 'failing', 'tick_errors': 3},
        't': 1796100000,
      });
      expect(a, isNotNull);
      expect(a!.sensorId, 'oak-pro-1');
      expect(a.camera.name, 'Luxonis OAK-D Pro');
      expect(a.camera.hasDepth, isTrue);
      expect(a.camera.hasOnboardAi, isTrue);
      expect(a.headingDeg, 137.0);
      expect(a.detectorStatus, 'failing');
      expect(a.detectorErrors, 3);
      expect(a.isFailing, isTrue);
    });

    test('announce without detector reads unknown health, never ok', () {
      final a = parseVisionCameraAnnounceJson({
        'type': 'sensor_announce',
        'kind': 'camera',
        'sensor': 'oak-pro-1',
        'camera': {'kind': 'oak', 'name': 'Luxonis OAK-D Pro'},
      });
      expect(a, isNotNull);
      expect(a!.detectorStatus, isNull);
      expect(a.detectorErrors, 0);
      expect(a.isFailing, isFalse);
    });

    test('unknown detector status string reads unknown, announce kept', () {
      final a = parseVisionCameraAnnounceJson({
        'type': 'sensor_announce',
        'kind': 'camera',
        'sensor': 'oak-pro-1',
        'camera': {'kind': 'oak', 'name': 'Luxonis OAK-D Pro'},
        'detector': {'status': 'weird', 'tick_errors': 'many'},
      });
      expect(a, isNotNull);
      expect(a!.detectorStatus, isNull);
      expect(a.detectorErrors, 0);
    });

    test('heading normalises past 360', () {
      final a = parseVisionCameraAnnounceJson({
        'type': 'sensor_announce',
        'kind': 'camera',
        'sensor': 'oak-pro-1',
        'camera': {'kind': 'oak', 'name': 'Luxonis OAK-D Pro'},
        'heading_deg': 370.0,
      });
      expect(a!.headingDeg, 10.0);
    });

    test('non-camera announces and malformed camera objects are null', () {
      expect(
          parseVisionCameraAnnounceJson({
            'type': 'sensor_announce',
            'kind': 'voxl',
            'sensor': 'voxl2',
            'camera': {'kind': 'oak', 'name': 'Luxonis OAK-D Pro'},
          }),
          isNull);
      expect(
          parseVisionCameraAnnounceJson({
            'type': 'sensor_announce',
            'kind': 'camera',
            'sensor': 'oak-pro-1',
          }),
          isNull);
      expect(parseVisionCameraAnnounceJson({'type': 'sensor_obs'}),
          isNull);
    });

    test('older announce never moves the freshness clock backwards', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(at: _t0));
      vision.noteCameraAnnounceForTest(
          _cam(at: _t0.subtract(const Duration(seconds: 30))));
      expect(vision.cameras['oak-pro-1']!.lastAnnounceAt, _t0);
    });
  });

  group('camera status + detail', () {
    test('unknown camera reads standby / nothing in view', () {
      final vision = VisionService();
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'standby');
      expect(vision.cameraDetailFor('oak-pro-1', now: _t0),
          'nothing in view');
    });

    test('fresh announce, nothing in view reads connected', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'connected');
      expect(vision.cameraDetailFor('oak-pro-1', now: _t0),
          'nothing in view');
    });

    test('fresh announce + sighting reads live with count', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'live');
      expect(vision.cameraDetailFor('oak-pro-1', now: _t0), '1 in view');
    });

    test('fresh failing detector reads error with tick count', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(detectorStatus: 'failing', detectorErrors: 3));
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'error');
      expect(vision.cameraDetailFor('oak-pro-1', now: _t0),
          'detector failing — 3 tick errors');
    });

    test('failing detector with zero errors still reads error', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(detectorStatus: 'failing', detectorErrors: 0));
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'error');
      expect(
          vision.cameraDetailFor('oak-pro-1', now: _t0), 'detector failing');
    });

    test('stale failing announce reads standby, not error', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(detectorStatus: 'failing', detectorErrors: 3));
      final late = _t0.add(const Duration(seconds: 61));
      expect(vision.cameraStatusFor('oak-pro-1', now: late), 'standby');
      expect(vision.cameraDetailFor('oak-pro-1', now: late),
          'gone quiet — last announce 1m ago');
    });

    test('stale announce with no failure reads gone quiet, not empty view',
        () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      final late = _t0.add(const Duration(seconds: 61));
      expect(vision.cameraStatusFor('oak-pro-1', now: late), 'standby');
      expect(vision.cameraDetailFor('oak-pro-1', now: late),
          'gone quiet — last announce 1m ago');
    });

    test('a fresh sighting beats the failing flag (live)', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(detectorStatus: 'failing', detectorErrors: 3));
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      expect(vision.cameraStatusFor('oak-pro-1', now: _t0), 'live');
    });
  });

  group('integrations detail: gone-quiet + N2', () {
    test('fresh announce, never seen: configured / no sightings yet', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      final s = vision.visionIntegrationSummary(now: _t0)!;
      expect(s.id, 'vision:oak-pro-1');
      expect(s.label, 'Vision camera (Luxonis OAK-D Pro)');
      expect(s.status, 'configured');
      expect(s.detail, 'no sightings yet');
    });

    test('summary id is stable whether or not a sighting is in view', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      expect(vision.visionIntegrationSummary(now: _t0)!.id,
          'vision:oak-pro-1');
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      final s = vision.visionIntegrationSummary(now: _t0)!;
      expect(s.status, 'live');
      expect(s.id, 'vision:oak-pro-1');
    });

    test('live: detections in view', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam());
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      final s = vision.visionIntegrationSummary(now: _t0)!;
      expect(s.status, 'live');
      expect(s.detail, '1 in view');
    });

    test('seen before, fresh announce, none recent: no sightings recently',
        () {
      final vision = VisionService();
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      vision.noteCameraAnnounceForTest(
          _cam(at: _t0.add(const Duration(seconds: 61))));
      final s = vision.visionIntegrationSummary(
          now: _t0.add(const Duration(seconds: 61)))!;
      expect(s.status, 'configured');
      expect(s.detail, 'no sightings recently');
    });

    test('gone quiet names since when (last-announce age)', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(at: _t0));
      final s = vision.visionIntegrationSummary(
          now: _t0.add(const Duration(seconds: 125)))!;
      expect(s.status, 'configured');
      expect(s.detail, contains('gone quiet'));
      expect(s.detail, contains('last announce 2m ago'));
      expect(s.detail, contains('no sightings yet'));
    });

    test('gone quiet after sightings says so', () {
      final vision = VisionService();
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      vision.noteCameraAnnounceForTest(_cam(at: _t0));
      final s = vision.visionIntegrationSummary(
          now: _t0.add(const Duration(seconds: 90)))!;
      expect(s.detail, contains('gone quiet'));
      expect(s.detail, contains('last announce 1m ago'));
      expect(s.detail, contains('sightings seen before'));
    });

    test('sightings with no camera at all read no sightings recently',
        () {
      final vision = VisionService();
      vision.ingestForTest(_det(timestamp: _t0));
      final s = vision.visionIntegrationSummary(
          now: _t0.add(const Duration(seconds: 61)))!;
      expect(s.status, 'configured');
      expect(s.detail, 'no sightings recently');
    });

    test('N2: a second fresh failing camera is not hidden by a healthy first',
        () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(sensorId: 'oak-pro-1', detectorStatus: 'ok'));
      vision.noteCameraAnnounceForTest(_cam(
        sensorId: 'uvc-2',
        name: 'USB 2.0 Camera',
        kind: 'uvc',
        detectorStatus: 'failing',
        detectorErrors: 5,
      ));
      final s = vision.visionIntegrationSummary(now: _t0)!;
      expect(s.status, 'error');
      expect(s.detail, 'detector failing — 5 tick errors');
    });

    test('N2: two failing cameras both named', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(
        sensorId: 'oak-pro-1',
        detectorStatus: 'failing',
        detectorErrors: 2,
      ));
      vision.noteCameraAnnounceForTest(_cam(
        sensorId: 'uvc-2',
        name: 'USB 2.0 Camera',
        kind: 'uvc',
        detectorStatus: 'failing',
        detectorErrors: 7,
      ));
      final s = vision.visionIntegrationSummary(now: _t0)!;
      expect(s.status, 'error');
      expect(s.detail, contains('detector failing — 7 tick errors'));
      expect(s.detail, contains('(2 cameras failing:'));
      expect(s.detail, contains('USB 2.0 Camera'));
    });

    test('stale failing camera does not report error', () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(
          _cam(detectorStatus: 'failing', detectorErrors: 3));
      final s = vision.visionIntegrationSummary(
          now: _t0.add(const Duration(seconds: 61)))!;
      expect(s.status, 'configured');
      expect(s.detail, contains('gone quiet'));
    });

    test('surface integrations() carries the vision entry first', () {
      final vision = VisionService();
      // Fresh announce: integrations() reads the real clock, so a
      // fixed _t0 announce reads gone-quiet a day later.
      vision.noteCameraAnnounceForTest(_cam(at: DateTime.now()));
      final surface = AppStateChatSurface(AppState(), vision: vision);
      final entries = surface.integrations();
      final entry = entries.firstWhere((i) => i.kind == 'vision');
      expect(entry.id, 'vision:oak-pro-1');
      expect(entry.label, contains('Luxonis OAK-D Pro'));
      expect(entry.status, 'configured');
      expect(entry.detail, 'no sightings yet');
    });

    test('surface integrations() omits vision when the service is absent',
        () {
      final surface = AppStateChatSurface(AppState());
      expect(surface.integrations().where((i) => i.kind == 'vision'),
          isEmpty);
    });
  });

  group('fleet vision fields (8)', () {
    test('fleetFields carries all eight keys with the right values', () {
      final d = _det(
        cls: 'airplane',
        bbox: const VisionBBox(
            xmin: 0.1, ymin: 0.2, xmax: 0.4, ymax: 0.5),
        bearingDeg: 12.0,
        compass: true,
        rangeMm: 8400,
        trackId: 7,
        model: 'rf-detr-nano',
        simulated: false,
        cameraHeadingDeg: 137.0,
      );
      final f = d.fleetFields();
      expect(f.keys.toSet(), {
        'visionLabel',
        'visionBbox',
        'visionSpatial',
        'visionModel',
        'visionTrackId',
        'visionSimulated',
        'visionCamera',
        'visionCameraHeadingDeg',
      });
      expect(f['visionLabel'], 'airplane');
      expect(f['visionBbox'], [0.1, 0.2, 0.4, 0.5]);
      // The OAK UDP path carries no 3D spatial — null, never invented.
      expect(f['visionSpatial'], isNull);
      expect(f['visionModel'], 'rf-detr-nano');
      expect(f['visionTrackId'], 7);
      expect(f['visionSimulated'], isFalse);
      expect(f['visionCameraHeadingDeg'], 137.0);
    });

    test('camera identity + heading are stamped at ingest from the registry',
        () {
      final vision = VisionService();
      vision.noteCameraAnnounceForTest(_cam(headingDeg: 137.0));
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: _t0));
      final stored = vision.latestDetectionsAt(_t0).single;
      expect(stored.camera?.name, 'Luxonis OAK-D Pro');
      expect(stored.cameraHeadingDeg, 137.0);
      final f = stored.fleetFields();
      expect((f['visionCamera'] as Map)['name'], 'Luxonis OAK-D Pro');
      expect(f['visionCameraHeadingDeg'], 137.0);
    });

    test('OAK parser passes simulated + model through to the fleet fields',
        () {
      final parser = OakBridgeParser(cameraHeadingDeg: 137.0);
      final dets = parser.feed(
          '{"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:bench-01",'
          '"t":1796100000,"zone":"air","zone_label":"airplane",'
          '"confidence":0.82,"simulated":true,"model":"rf-detr-nano"}');
      expect(dets, isEmpty); // completed by BEARING
      final done = parser.feed(
          '{"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:bench-01",'
          '"t":1796100000,"bearing_deg":12.3,"confidence":0.82}');
      expect(done, hasLength(1));
      expect(done.single.simulated, isTrue);
      expect(done.single.model, 'rf-detr-nano');
      expect(done.single.cameraHeadingDeg, 137.0);
      expect(done.single.fleetFields()['visionSimulated'], isTrue);
      expect(done.single.fleetFields()['visionModel'], 'rf-detr-nano');
    });

    test('a person never reaches the fleet fields', () {
      final vision = VisionService();
      vision.ingestForTest(_det(cls: 'person', timestamp: _t0));
      vision.ingestForTest(_det(cls: 'airplane', timestamp: _t0));
      final fields =
          vision.latestDetectionsAt(_t0).map((d) => d.fleetFields()).toList();
      expect(fields, hasLength(1));
      expect(fields.single['visionLabel'], 'airplane');
    });
  });

  group('model snapshot (no range)', () {
    test('snapshotDetections strips range_mm even when depth measured it',
        () {
      final vision = VisionService();
      // Fresh detection: snapshotDetections() reads the real clock.
      final now = DateTime.now();
      vision.ingestForTest(_det(rangeMm: 5100, timestamp: now));
      final rows = vision.snapshotDetections();
      expect(rows, hasLength(1));
      expect(rows.single.containsKey('range_mm'), isFalse);
      expect(rows.single['class'], 'airplane');
      // The raw detection keeps its measured range for the app —
      // only the model context drops it.
      expect(vision.latestDetectionsAt(now).single.rangeMm, 5100);
    });
  });

  group('feed announce wiring', () {
    test('service registers announces delivered by a feed stream',
        () async {
      final vision = VisionService();
      final feed = _AnnouncingFeed(_cam());
      vision.attachFeed(feed);
      await Future<void>.delayed(Duration.zero);
      expect(vision.cameras.containsKey('oak-pro-1'), isTrue);
      expect(vision.visionConnected(now: _t0), isTrue);
      vision.dispose();
    });

    test('UVC feed announces its camera on listen', () async {
      final feed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: '7', name: 'USB 2.0 Camera'),
      );
      final first = await feed.cameraAnnounces.first
          .timeout(const Duration(seconds: 5));
      expect(first.sensorId, 'uvc:7');
      expect(first.camera.kind, 'uvc');
      expect(first.camera.name, 'USB 2.0 Camera');
      expect(first.camera.hasDepth, isFalse);
      expect(first.camera.hasOnboardAi, isFalse);
      expect(first.detectorStatus, isNull);
      feed.dispose();
    });

    test('UVC announce registers in the service and reads connected', () async {
      final vision = VisionService();
      final feed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: '7', name: 'USB 2.0 Camera'),
      );
      vision.attachFeed(feed);
      await Future<void>.delayed(Duration.zero);
      expect(vision.cameras.containsKey('uvc:7'), isTrue);
      expect(vision.visionConnected(), isTrue);
      expect(
          vision.cameraStatusFor('uvc:7'), 'connected');
      vision.dispose();
      feed.dispose();
    });
  });

  group('camera_status Jev action', () {
    test('no cameras: says so and points at the bridge', () async {
      final controller = ChatHarnessController(
        surface: _FakeVisionSurface(),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('what camera is this');
      final last = controller.messages.last.text;
      expect(last, contains('No camera recognized yet'));
      expect(last, contains('vision_bridge.py'));
    });

    test('one OAK camera in view: identity, live, what it sees',
        () async {
      final now = DateTime.now();
      final snap = ChatStatusSnapshot(
        polling: false,
        simulatedMode: false,
        driverCount: 0,
        linkCount: 0,
        disturbedLinks: const [],
        linkDrivers: const {},
        latestEvent: null,
        integrations: const [],
        vision: [
          _det(
            cls: 'airplane',
            conf: 0.8,
            bearingDeg: 12.0,
            compass: true,
            direction: VisionDirection.inbound,
            source: 'oak-pro-1',
            timestamp: now,
          ),
        ],
        visionConnected: true,
        visionEverConnected: true,
        cameras: [_cam(at: now)],
      );
      final controller = ChatHarnessController(
        surface: _VisionSnapshotSurface(snap),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('what camera is this');
      final last = controller.messages.last.text;
      expect(last, contains('Luxonis OAK-D Pro'));
      expect(last, contains('live'));
      expect(last, contains('1 in view'));
      expect(last, contains('airplane'));
      expect(last, contains('inbound'));
      expect(last, contains('Settings live on the bridge'));
    });

    test('failing detector reads error with the tick count', () async {
      final now = DateTime.now();
      final snap = ChatStatusSnapshot(
        polling: false,
        simulatedMode: false,
        driverCount: 0,
        linkCount: 0,
        disturbedLinks: const [],
        linkDrivers: const {},
        latestEvent: null,
        integrations: const [],
        cameras: [
          _cam(at: now, detectorStatus: 'failing', detectorErrors: 3),
        ],
      );
      final controller = ChatHarnessController(
        surface: _VisionSnapshotSurface(snap),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('tell me about the camera');
      final last = controller.messages.last.text;
      expect(last, contains('error'));
      expect(last, contains('detector failing — 3 tick errors'));
    });

    test('camera phrases route to camera_status, not status', () async {
      final controller = ChatHarnessController(
        surface: _FakeVisionSurface(),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('what can the camera do');
      expect(controller.messages.last.text,
          contains('No camera recognized yet'));
    });

    test('stale camera reads gone quiet, not nothing in view', () async {
      final snap = ChatStatusSnapshot(
        polling: false,
        simulatedMode: false,
        driverCount: 0,
        linkCount: 0,
        disturbedLinks: const [],
        linkDrivers: const {},
        latestEvent: null,
        integrations: const [],
        cameras: [
          _cam(at: DateTime.now().subtract(const Duration(minutes: 2))),
        ],
      );
      final controller = ChatHarnessController(
        surface: _VisionSnapshotSurface(snap),
        classifier: _FakeVisionClassifier(),
        store: MemoryChatHarnessStore(),
      );
      await controller.init();
      await controller.submit('what camera is this');
      final last = controller.messages.last.text;
      expect(last, contains('standby'));
      expect(last, contains('gone quiet'));
      expect(last, contains('last announce 2m ago'));
    });
  });

  group('statusSnapshot vision fields', () {
    test('surface fills vision fields from the service', () {
      final vision = VisionService();
      final now = DateTime.now();
      vision.noteCameraAnnounceForTest(_cam(at: now));
      vision.ingestForTest(_det(source: 'oak-pro-1', timestamp: now));
      final surface = AppStateChatSurface(AppState(), vision: vision);
      final snap = surface.statusSnapshot();
      expect(snap.visionConnected, isTrue);
      expect(snap.visionEverConnected, isTrue);
      expect(snap.cameras, hasLength(1));
      expect(snap.cameras.single.camera.name, 'Luxonis OAK-D Pro');
      expect(snap.vision, hasLength(1));
      expect(snap.vision.single.cocoClass, 'airplane');
    });

    test('surface leaves vision fields empty without a service', () {
      final surface = AppStateChatSurface(AppState());
      final snap = surface.statusSnapshot();
      expect(snap.visionConnected, isFalse);
      expect(snap.visionEverConnected, isFalse);
      expect(snap.cameras, isEmpty);
      expect(snap.vision, isEmpty);
    });
  });
}

class _CountingDetector implements VisionDetector {
  _CountingDetector({this.onDetect});

  final void Function()? onDetect;

  @override
  RfDetrConfig get config => const RfDetrConfig();

  @override
  bool get available => true;

  @override
  String get statusLine => 'counting test detector';

  @override
  Future<List<VisionDetection>> detect(VisionFrame frame) async {
    onDetect?.call();
    return [
      VisionDetection(
        cocoClass: 'airplane',
        confidence: 0.9,
        source: 'test-detector',
        timestamp: DateTime.now(),
      ),
    ];
  }
}

class _FakeVisionClassifier implements ChatClassifierSource {
  @override
  bool get modelAvailable => false;
  @override
  String get modelName => 'none';
  @override
  ClassifierVerdict? latestVerdict() => null;
}

/// Minimal surface for the vision hook tests: only the members the
/// status + snapshot path touches are implemented; the rest fall
/// through to Fake (they are never called on this path).
class _FakeVisionSurface extends Fake implements ChatActionSurface {
  @override
  double get dipThreshold => 6.0;
  @override
  double get wifiDipThresholdDb => 6.0;
  @override
  List<ChatRadioRef> get radios => const [];
  @override
  Set<String> get nodeIds => const {};
  @override
  Set<String> get linkKeys => const {};
  @override
  ChatEventSummary? get latestEvent => null;
  @override
  ChatStatusSnapshot statusSnapshot() => const ChatStatusSnapshot(
        polling: false,
        simulatedMode: false,
        driverCount: 0,
        linkCount: 0,
        disturbedLinks: [],
        linkDrivers: {},
        latestEvent: null,
        integrations: [],
      );
}

/// Surface whose status snapshot is fixed, so the camera answer
/// can be exercised against a chosen camera + in-view list
/// without a live VisionService.
class _VisionSnapshotSurface extends Fake implements ChatActionSurface {
  _VisionSnapshotSurface(this.snapshot);

  final ChatStatusSnapshot snapshot;

  @override
  double get dipThreshold => 6.0;
  @override
  double get wifiDipThresholdDb => 6.0;
  @override
  List<ChatRadioRef> get radios => const [];
  @override
  Set<String> get nodeIds => const {};
  @override
  Set<String> get linkKeys => const {};
  @override
  ChatEventSummary? get latestEvent => null;
  @override
  ChatStatusSnapshot statusSnapshot() => snapshot;
}

/// A feed that is available but emits nothing — the "connected,
/// nothing in view" leg of [VisionService.visionSummaryLine].
class _AvailableFeed implements VisionFeed {
  @override
  String get feedId => 'test-available';

  @override
  String get label => 'test feed';

  @override
  bool get available => true;

  @override
  String get statusLine => 'test feed available';

  @override
  Stream<VisionDetection> get detections => const Stream.empty();

  @override
  Stream<VisionCameraState> get cameraAnnounces => const Stream.empty();

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}

/// A feed whose cameraAnnounces stream emits one canned announce
/// — the feed-to-service announce wiring leg.
class _AnnouncingFeed implements VisionFeed {
  _AnnouncingFeed(this.announce);

  final VisionCameraState announce;

  @override
  String get feedId => 'test-announcing';

  @override
  String get label => 'test feed';

  @override
  bool get available => true;

  @override
  String get statusLine => 'test feed available';

  @override
  Stream<VisionDetection> get detections => const Stream.empty();

  @override
  Stream<VisionCameraState> get cameraAnnounces =>
      Stream<VisionCameraState>.value(announce);

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  void dispose() {}
}
