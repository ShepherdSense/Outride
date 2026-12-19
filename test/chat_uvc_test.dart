/// UVC discovery + generic camera feed tests (no real USB hardware
/// here: the package seams are faked — discovery via an injected
/// lister, frames via a fake [UvcCameraSession]).
library;

import 'dart:typed_data';

import 'package:flutter_ffi_uvc/flutter_ffi_uvc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/chat_vision.dart';
import 'package:outride/services/uvc_camera_feed.dart';

class _FakeDetector implements VisionDetector {
  _FakeDetector({this.returned = const []});

  final List<VisionDetection> returned;

  @override
  RfDetrConfig get config => const RfDetrConfig();

  @override
  bool get available => true;

  @override
  String get statusLine => 'fake detector';

  @override
  Future<List<VisionDetection>> detect(VisionFrame frame) async => returned;
}

class _FakeSession implements UvcCameraSession {
  _FakeSession({required this.frames});

  final List<UvcRgbFrame> frames;
  final List<int> opened = [];
  int startPreviewCalls = 0;
  int stopCalls = 0;
  int closeCalls = 0;
  int disposeCalls = 0;
  int _seq = 0;
  int _frameIdx = 0;

  @override
  Future<bool> ensurePermission() async => true;

  @override
  Future<void> open(int deviceId) async {
    opened.add(deviceId);
  }

  @override
  Future<bool> startPreview() async {
    startPreviewCalls++;
    return true;
  }

  @override
  int latestSequence() => ++_seq;

  @override
  UvcRgbFrame? copyLatestFrame() {
    if (_frameIdx >= frames.length) return frames.last;
    return frames[_frameIdx++];
  }

  @override
  Future<void> stopPreview() async {
    stopCalls++;
  }

  @override
  Future<void> close() async {
    closeCalls++;
  }

  @override
  void dispose() {
    disposeCalls++;
  }
}

class _FailingSession extends _FakeSession {
  _FailingSession() : super(frames: const []);

  @override
  Future<void> open(int deviceId) async {
    throw StateError('no such camera');
  }
}

UvcRgbFrame _frame(int width, int height, int value) => UvcRgbFrame(
      width: width,
      height: height,
      rgbBytes: Uint8List(width * height * 3)..fillRange(0, width * height * 3, value),
    );

class _FakeDiscovery implements UvcDiscovery {
  _FakeDiscovery(this._list);
  final List<UvcCameraInfo> Function() _list;
  @override
  bool get available => true;
  @override
  String get statusLine => 'fake discovery';
  @override
  Future<List<UvcCameraInfo>> discover() async => _list();
}

class _GatedDiscovery implements UvcDiscovery {
  final _completer = Future<List<UvcCameraInfo>>.delayed(
      const Duration(days: 1), () => const []);
  List<UvcCameraInfo>? _released;
  void release(List<UvcCameraInfo> cams) => _released = cams;
  @override
  bool get available => true;
  @override
  String get statusLine => 'gated';
  @override
  Future<List<UvcCameraInfo>> discover() async {
    // Poll release flag so the test controls completion timing.
    while (_released == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return _released!;
  }
}

void main() {
  group('FfiUvcDiscovery', () {
    test('maps package devices to UvcCameraInfo', () async {
      final discovery = FfiUvcDiscovery(
        lister: () async => [
          const UvcUsbDevice(
            deviceId: 42,
            deviceName: '/dev/video0',
            vendorId: 0x046d,
            productId: 0x0825,
            productName: 'HD Pro Webcam',
            manufacturerName: 'Logitech',
            serialNumber: 'ABC',
            hasPermission: true,
          ),
        ],
      );
      final cameras = await discovery.discover();
      expect(discovery.available, isTrue);
      expect(cameras, hasLength(1));
      expect(cameras.single.id, '42');
      expect(cameras.single.name, contains('HD Pro Webcam'));
      expect(cameras.single.vendorId, 0x046d);
      expect(cameras.single.productId, 0x0825);
    });

    test('a failed list returns no cameras and records the error', () async {
      final discovery = FfiUvcDiscovery(
        lister: () async => throw StateError('usb exploded'),
      );
      final cameras = await discovery.discover();
      expect(cameras, isEmpty);
      expect(discovery.available, isFalse);
      expect(discovery.statusLine, contains('usb exploded'));
    });
  });

  group('rgbaToRgb', () {
    test('strips the alpha channel', () {
      final rgba = Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 0]);
      expect(rgbaToRgb(rgba), Uint8List.fromList([10, 20, 30, 40, 50, 60]));
    });
  });

  group('FrameMotionGate', () {
    test('first frame never reports motion; identical frame is still',
        () {
      final gate = FrameMotionGate();
      final frame = Uint8List(8 * 8 * 3);
      expect(gate.moved(frame, 8, 8), isFalse);
      expect(gate.moved(frame, 8, 8), isFalse);
    });

    test('a changed frame reports motion', () {
      final gate = FrameMotionGate();
      final dark = Uint8List(8 * 8 * 3);
      final bright = Uint8List(8 * 8 * 3)..fillRange(0, 8 * 8 * 3, 200);
      expect(gate.moved(dark, 8, 8), isFalse);
      expect(gate.moved(bright, 8, 8), isTrue);
    });
  });

  group('UvcCameraFeed', () {
    test('streams detections when a detector exists', () async {
      final detection = VisionDetection(
        cocoClass: 'airplane',
        confidence: 0.9,
        source: 'uvc-test',
      );
      final session = _FakeSession(
        frames: [_frame(8, 8, 0), _frame(8, 8, 200)],
      );
      final feed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: '42', name: 'Test Cam'),
        detector: _FakeDetector(returned: [detection]),
        sessionFactory: () => session,
      );
      final seen = <VisionDetection>[];
      final sub = feed.detections.listen(seen.add);
      await feed.start();
      expect(session.opened, [42]);
      expect(session.startPreviewCalls, 1);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(seen, hasLength(1));
      expect(seen.single.cocoClass, 'airplane');
      await feed.stop();
      expect(session.stopCalls, 1);
      expect(session.closeCalls, 1);
      await sub.cancel();
      feed.dispose();
    });

    test('without a detector it connects and streams motion-only',
        () async {
      final session = _FakeSession(
        frames: [_frame(8, 8, 0), _frame(8, 8, 200)],
      );
      final feed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: '42', name: 'Test Cam'),
        sessionFactory: () => session,
      );
      final seen = <VisionDetection>[];
      final sub = feed.detections.listen(seen.add);
      await feed.start();
      expect(session.opened, [42], reason: 'auto-connect opens it');
      expect(feed.statusLine, contains('motion-only'));
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(seen, hasLength(1));
      expect(seen.single.cocoClass, 'motion',
          reason: 'never a guessed object class');
      expect(seen.single.rangeMm, isNull);
      await feed.stop();
      await sub.cancel();
      feed.dispose();
    });

    test('a start failure is reported, not thrown', () async {
      final feed = UvcCameraFeed(
        camera: const UvcCameraInfo(id: '42', name: 'Test Cam'),
        detector: _FakeDetector(),
        sessionFactory: _FailingSession.new,
      );
      await feed.start();
      expect(feed.available, isFalse);
      expect(feed.statusLine, contains('failed to start'));
      expect(feed.statusLine, contains('no such camera'));
      feed.dispose();
    });
  });

  group('UvcCameraManager hot-plug', () {
    test('plug attaches listed (no capture), activate starts, '
        'unplug detaches, replug reattaches listed',
        () async {
      final vision = VisionService();
      var present = <UvcCameraInfo>[];
      final discovery = _FakeDiscovery(() => present);
      final sessions = <_FakeSession>[];
      final manager = UvcCameraManager(
        vision: vision,
        discovery: discovery,
        feedFactory: (cam) => UvcCameraFeed(
          camera: cam,
          discovery: discovery,
          sessionFactory: () {
            final s = _FakeSession(frames: [_frame(8, 8, 0)]);
            sessions.add(s);
            return s;
          },
        ),
      );
      await manager.pollOnce();
      expect(manager.cameras, isEmpty);
      expect(manager.statusLine, contains('plug one in'));

      present = [const UvcCameraInfo(id: '7', name: 'New Cam')];
      await manager.pollOnce();
      expect(manager.cameras.single.name, 'New Cam');
      expect(vision.feeds, hasLength(1));
      expect(manager.statusLine, contains('New Cam'));
      // List-first (Dec 15): a hot-plugged camera is listed
      // DEACTIVATED — no capture session until the operator
      // activates its tile.
      expect(manager.feeds.single.enabled, isFalse);
      expect(sessions, isEmpty,
          reason: 'no capture before ACTIVATE');

      // ACTIVATE starts capture on the listed feed.
      await manager.feeds.single.setEnabled(true);
      expect(sessions.single.opened, [7]);

      // No duplicate attach on steady-state polls.
      await manager.pollOnce();
      expect(vision.feeds, hasLength(1));
      expect(sessions, hasLength(1));

      present = [];
      await manager.pollOnce();
      expect(manager.cameras, isEmpty);
      expect(vision.feeds, isEmpty);
      expect(sessions.single.closeCalls, 1);
      expect(sessions.single.disposeCalls, 1);

      present = [const UvcCameraInfo(id: '7', name: 'New Cam')];
      await manager.pollOnce();
      expect(vision.feeds, hasLength(1));
      // Replug re-lists deactivated; it does not resume capture
      // on its own (the persisted active set has no entry here).
      expect(manager.feeds.single.enabled, isFalse);
      expect(sessions, hasLength(1));
      await manager.stop();
      expect(vision.feeds, isEmpty);
      vision.dispose();
    });

    test('stop during an in-flight poll does not resurrect a feed',
        () async {
      final vision = VisionService();
      final gate = _GatedDiscovery();
      final manager = UvcCameraManager(
        vision: vision,
        discovery: gate,
        feedFactory: (cam) => UvcCameraFeed(
          camera: cam,
          discovery: gate,
          sessionFactory: () => _FakeSession(frames: [_frame(8, 8, 0)]),
        ),
      );
      final poll = manager.pollOnce();
      await manager.stop();
      gate.release([const UvcCameraInfo(id: '9', name: 'Late Cam')]);
      await poll;
      expect(manager.cameras, isEmpty);
      expect(vision.feeds, isEmpty);
      vision.dispose();
    });
  });
}
