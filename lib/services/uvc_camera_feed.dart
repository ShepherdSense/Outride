/// Generic UVC camera feed for the chat harness vision layer.
///
/// OAK-D Pro is camera one, but ANY USB camera plugged in must be
/// discoverable — hit the button, the app lists it, the operator
/// talks to it. Discovery + raw frames come from
/// `flutter_ffi_uvc` ^1.3.1 (libuvc; Android + Windows + Linux +
/// macOS; UVC discovery + raw frames, RGB only — NO stereo depth:
/// OAK-D Pro depth only comes via the DepthAI SDK, never UVC).
///
/// The package RESOLVES (pub.dev, 2026-12-09) and
/// [FfiUvcDiscovery] is the live discovery; [UvcCameraManager]
/// polls it so any USB camera plugged in auto-connects (and
/// unplugging detaches it) — Jeremy's universal-interface ask,
/// Dec 14 2026. [UvcCameraFeed] opens the camera, polls RGB
/// frames and gates on motion. The class detector is still
/// [UnavailableDetector] — no verified RF-DETR runtime for
/// Flutter in this build — so without one the feed streams
/// honest MOTION-ONLY sightings (class `motion`, bearing from
/// the motion centroid, never a guessed object class, never a
/// person identity). The OAK bridge feed remains the live
/// class-detector path.
///
/// Depth note: a UVC feed never yields stereo depth, so
/// detections from it always have `rangeMm == null` — bearing
/// from the box centre + HFOV only, never a fabricated range.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/foundation.dart' show ValueNotifier;

import 'uvc_ffi.dart';
export 'uvc_ffi.dart';

import 'chat_vision.dart';

/// One discoverable USB camera.
class UvcCameraInfo {
  const UvcCameraInfo({
    required this.id,
    required this.name,
    this.vendorId,
    this.productId,
  });

  /// Stable id for the device — the package-provided USB device
  /// id (see [FfiUvcDiscovery]).
  final String id;
  final String name;
  final int? vendorId;
  final int? productId;

  @override
  String toString() => '$name ($id)';
}

/// Discovery seam: list the USB cameras currently attached.
/// The real implementation is [FfiUvcDiscovery];
/// [UnavailableUvcDiscovery] is the honest fallback when the
/// package call fails (see its doc).
abstract class UvcDiscovery {
  bool get available;
  String get statusLine;
  Future<List<UvcCameraInfo>> discover();
}

/// Honest fallback: discovery is not working, so it reports
/// unavailable and returns no cameras — never a crash, never a
/// fake camera list. Used when the package call itself is
/// unavailable; [FfiUvcDiscovery] covers the normal failure
/// path (a failed list) on its own.
class UnavailableUvcDiscovery implements UvcDiscovery {
  const UnavailableUvcDiscovery();

  @override
  bool get available => false;

  @override
  String get statusLine =>
      'UVC discovery unavailable — flutter_ffi_uvc is not usable '
      'in this build. See lib/services/uvc_camera_feed.dart.';

  @override
  Future<List<UvcCameraInfo>> discover() async => const [];
}

/// One RGB frame from a UVC camera session.
class UvcRgbFrame {
  const UvcRgbFrame({
    required this.width,
    required this.height,
    required this.rgbBytes,
    this.rgbaBytes,
  });

  final int width;
  final int height;

  /// RGB bytes, width * height * 3, row-major.
  final Uint8List rgbBytes;

  /// RGBA bytes when the source already had them, so the tile
  /// can decode without a second per-pixel conversion loop
  /// (freeze fix Dec 14: double conversion at full res on the
  /// UI isolate wedged the app).
  final Uint8List? rgbaBytes;
}

/// Downscale RGBA to at most [maxWidth] wide, emitting RGB +
/// RGBA in ONE stride-sampled pass. Full-res frames never
/// reach the UI isolate's per-pixel loops.
UvcRgbFrame downscaleRgbaFrame(Uint8List rgba, int width, int height,
    {int maxWidth = 640}) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return UvcRgbFrame(width: 0, height: 0, rgbBytes: Uint8List(0));
  }
  final cap = maxWidth <= 0 ? 640 : maxWidth;
  final longest = width > height ? width : height;
  final step = longest <= cap ? 1 : (longest + cap - 1) ~/ cap;
  final w = (width + step - 1) ~/ step;
  final h = (height + step - 1) ~/ step;
  final rgb = Uint8List(w * h * 3);
  final out = Uint8List(w * h * 4);
  var o = 0, o4 = 0;
  for (var y = 0; y < height; y += step) {
    final row = y * width * 4;
    for (var x = 0; x < width; x += step) {
      final i = row + x * 4;
      rgb[o++] = rgba[i];
      rgb[o++] = rgba[i + 1];
      rgb[o++] = rgba[i + 2];
      out[o4++] = rgba[i];
      out[o4++] = rgba[i + 1];
      out[o4++] = rgba[i + 2];
      out[o4++] = 255;
    }
  }
  return UvcRgbFrame(width: w, height: h, rgbBytes: rgb, rgbaBytes: out);
}

/// Strip the alpha channel: RGBA (4 bytes/px, as
/// `flutter_ffi_uvc` delivers) → RGB (3 bytes/px, as
/// [VisionFrame] wants).
Uint8List rgbaToRgb(Uint8List rgba) {
  final n = rgba.length ~/ 4;
  final rgb = Uint8List(n * 3);
  for (var i = 0; i < n; i++) {
    rgb[i * 3] = rgba[i * 4];
    rgb[i * 3 + 1] = rgba[i * 4 + 1];
    rgb[i * 3 + 2] = rgba[i * 4 + 2];
  }
  return rgb;
}

/// Coarse motion gate over RGB frames: downsamples to a small
/// luma grid and reports motion when the mean absolute change
/// since the previous frame exceeds [threshold]. The first frame
/// never reports motion — there is nothing to compare against.
/// This is the UVC equivalent of the OAK bridge's MOTION
/// datagrams: the camera itself does not say "something moved",
/// so the feed watches for change.
class FrameMotionGate {
  FrameMotionGate({
    this.threshold = 10.0,
    this.gridW = 32,
    this.gridH = 18,
  });

  final double threshold;
  final int gridW;
  final int gridH;

  List<int>? _prev;

  /// Normalised x (0..1) of the changed-cell centroid on the last
  /// [moved] call that reported motion; null otherwise.
  double? lastMotionCentroidX;

  bool moved(Uint8List rgb, int width, int height) {
    final cur = <int>[];
    for (var gy = 0; gy < gridH; gy++) {
      for (var gx = 0; gx < gridW; gx++) {
        final x = (gx * width) ~/ gridW;
        final y = (gy * height) ~/ gridH;
        final idx = (y * width + x) * 3;
        if (idx + 2 >= rgb.length) {
          cur.add(0);
          continue;
        }
        cur.add((rgb[idx] * 3 + rgb[idx + 1] * 6 + rgb[idx + 2]) ~/ 10);
      }
    }
    final prev = _prev;
    _prev = cur;
    if (prev == null) return false;
    var sum = 0;
    var weightedX = 0.0;
    for (var i = 0; i < cur.length; i++) {
      final d = (cur[i] - prev[i]).abs();
      sum += d;
      weightedX += d * ((i % gridW) + 0.5) / gridW;
    }
    final moved = sum / cur.length > threshold;
    lastMotionCentroidX = moved && sum > 0 ? weightedX / sum : null;
    return moved;
  }

  void reset() {
    _prev = null;
    lastMotionCentroidX = null;
  }
}

/// Minimal camera-session seam: the only `UvcCamera` calls the
/// feed makes. The real session wraps one `UvcCamera()` instance
/// per feed (each instance owns its own native session, so
/// several cameras can stream at once). Tests substitute a fake.
abstract class UvcCameraSession {
  Future<bool> ensurePermission();
  Future<void> open(int deviceId);
  Future<bool> startPreview();
  int latestSequence();
  UvcRgbFrame? copyLatestFrame();
  Future<void> stopPreview();
  Future<void> close();
  void dispose();
}

/// A [VisionFeed] over one generic USB camera.
///
/// [start] opens the camera and streams RGB frames through the
/// motion gate. With a detector, motion frames run it; with the
/// stock [UnavailableDetector] the feed emits motion-only
/// sightings (class `motion` + centroid bearing) — connected
/// and honest, never a guessed class. The person filter runs
/// in [VisionService], not here. A UVC feed never yields
/// stereo depth, so its detections always have
/// `rangeMm == null`.
class UvcCameraFeed implements VisionFeed {
  UvcCameraFeed({
    required this.camera,
    UvcDiscovery? discovery,
    VisionDetector? detector,
    UvcCameraSession Function()? sessionFactory,
  })  : discovery = discovery ?? FfiUvcDiscovery(),
        detector = detector ?? UnavailableDetector(),
        _sessionFactory = sessionFactory ?? FfiUvcCameraSession.new;

  final UvcCameraInfo camera;
  final UvcDiscovery discovery;
  final VisionDetector detector;
  final UvcCameraSession Function() _sessionFactory;

  final StreamController<VisionDetection> _out =
      StreamController<VisionDetection>.broadcast();
  late final VisionMotionTrigger _trigger =
      VisionMotionTrigger(detector: detector);
  final FrameMotionGate _motion = FrameMotionGate();
  UvcCameraSession? _session;
  Timer? _pollTimer;
  int _lastSequence = -1;
  bool _running = false;
  String? _startError;
  DateTime? _lastMotionEmit;
  int _generation = 0;
  bool _disposed = false;
  bool _polling = false;
  DateTime? _lastMotionCheck;
  int _fpsCount = 0;
  DateTime _fpsWindowStart = DateTime.now();

  /// Measured delivered frames/sec (honest tile rate).
  final ValueNotifier<double> frameFps = ValueNotifier<double>(0);

  /// Latest RGB frame for the live Camera split-screen tiles.
  /// Updated on every polled frame (motion or not) so the
  /// operator sees the actual feed, not just sightings.
  final ValueNotifier<UvcRgbFrame?> latestFrame =
      ValueNotifier<UvcRgbFrame?>(null);

  bool get running => _running;

  /// Operator on/off (Dec 15): off stops capture + polling +
  /// detection emission entirely; on restarts the feed.
  bool _enabled = true;
  bool get enabled => _enabled;
  Future<void> _enableChain = Future<void>.value();
  Future<void> setEnabled(bool on) {
    // Desired state synchronously; serialize start/stop execution:
    // rapid toggle overlapping stop+start locked up (Dec 15).
    _enabled = on;
    _enableChain = _enableChain.then((_) async {
      if (_disposed) return;
      if (on) {
        await start();
      } else {
        await stop();
      }
    }).catchError((_) {});
    return _enableChain;
  }

  String? get startError => _startError;

  /// Camera announces for this camera (one per discovered device).
  /// A UVC camera has no bridge to announce for it, so the feed
  /// announces itself: once on first listen (the service
  /// subscribes at attach time) and every 30 s after, so the
  /// announce stays inside the 60 s freshness horizon while the
  /// feed is attached. Detector health is unknown on this path
  /// (no detector runs on the camera) — never claimed ok.
  StreamController<VisionCameraState>? _announceController;
  Timer? _announceTimer;

  @override
  Stream<VisionCameraState> get cameraAnnounces {
    _announceController ??= StreamController<VisionCameraState>(
      onListen: _emitAnnounce,
      onCancel: () {
        _announceTimer?.cancel();
        _announceTimer = null;
      },
    );
    return _announceController!.stream;
  }

  void _emitAnnounce() {
    _announceTimer?.cancel();
    _announceTimer =
        Timer.periodic(const Duration(seconds: 30), (_) => _addAnnounce());
    _addAnnounce();
  }

  void _addAnnounce() {
    final c = _announceController;
    if (c == null || c.isClosed) return;
    // A camera that failed to start must not announce as
    // connected forever (review Dec 14).
    if (_startError != null) return; // failed start: not connected
    c.add(VisionCameraState(
      sensorId: feedId,
      camera: VisionCameraInfo(
        kind: 'uvc',
        name: camera.name,
        hasDepth: false,
        hasOnboardAi: false,
        deviceId: camera.id,
      ),
      lastAnnounceAt: DateTime.now(),
    ));
  }

  @override
  String get feedId => 'uvc:${camera.id}';

  @override
  String get label => camera.name;

  /// Available when discovery works and the camera did not fail
  /// to start. The detector gates STREAMING, not availability:
  /// a camera with no detector is still listed.
  @override
  bool get available => discovery.available && _startError == null;

  @override
  String get statusLine {
    if (!discovery.available) return discovery.statusLine;
    if (_startError != null) {
      return 'UVC camera ${camera.name} failed to start: $_startError';
    }
    if (!_running) return 'UVC camera ${camera.name} ready.';
    if (!detector.available) {
      return 'UVC camera ${camera.name} connected — motion-only '
          '(no on-device class detector yet).';
    }
    return 'UVC camera ${camera.name} streaming.';
  }

  @override
  Stream<VisionDetection> get detections => _out.stream;

  @override
  Future<void> start() async {
    if (_running || !_enabled || _disposed) return;
    if (!discovery.available) return;
    final gen = ++_generation;
    _startError = null;
    try {
      final session = _sessionFactory();
      _session = session;
      final permitted = await session.ensurePermission();
      if (!permitted) throw StateError('camera permission required');
      final deviceId = int.tryParse(camera.id);
      if (deviceId == null) throw StateError('bad camera id ${camera.id}');
      await session.open(deviceId);
      final ok = await session.startPreview();
      if (!ok) throw StateError('no preview mode started');
      if (gen != _generation) {
        // stop()/dispose() landed mid-start: do not resurrect.
        try {
          await session.stopPreview();
        } catch (_) {}
        try {
          await session.close();
        } catch (_) {}
        session.dispose();
        if (identical(_session, session)) _session = null;
        return;
      }
      _running = true;
      _lastSequence = -1;
      _motion.reset();
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 33), // 30 fps target; drop-never-queue
        (_) => unawaited(_pollOnce()),
      );
    } catch (e) {
      _startError = '$e';
      try {
        await _session?.close();
      } catch (_) {}
      _session?.dispose();
      _session = null;
    }
  }

  Future<void> _pollOnce() async {
    if (_polling) return; // backpressure: drop, never queue
    _polling = true;
    try {
      await _pollInner();
    } finally {
      _polling = false;
    }
  }

  Future<void> _pollInner() async {
    final session = _session;
    if (!_running || session == null) return;
    final seq = session.latestSequence();
    if (seq == _lastSequence) return;
    _lastSequence = seq;
    final frame = session.copyLatestFrame();
    if (frame == null) return;
    latestFrame.value = frame;
    _fpsCount++;
    final nowFps = DateTime.now();
    final elapsed = nowFps.difference(_fpsWindowStart).inMilliseconds;
    if (elapsed >= 1000) {
      frameFps.value = _fpsCount * 1000 / elapsed;
      _fpsCount = 0;
      _fpsWindowStart = nowFps;
    }
    // Motion gate at 4 Hz on a small downscale, off the 30 fps
    // display path.
    if (_lastMotionCheck != null &&
        nowFps.difference(_lastMotionCheck!) <
            const Duration(milliseconds: 250)) {
      return;
    }
    _lastMotionCheck = nowFps;
    final small = frame.rgbaBytes != null
        ? downscaleRgbaFrame(frame.rgbaBytes!, frame.width, frame.height,
            maxWidth: 320)
        : frame;
    if (!_motion.moved(small.rgbBytes, small.width, small.height)) return;
    if (!detector.available) {
      final now = DateTime.now();
      if (_lastMotionEmit != null &&
          now.difference(_lastMotionEmit!) < const Duration(seconds: 2)) {
        return;
      }
      _lastMotionEmit = now;
      final cx = _motion.lastMotionCentroidX ?? 0.5;
      if (!_out.isClosed) {
        _out.add(VisionDetection(
          cocoClass: 'motion',
          // Not a detector confidence: 1.0 = motion gate fired.
          confidence: 1.0,
          // Coarse side only — HFOV of an arbitrary USB camera
          // is unknown, so no exact bearing is claimed.
          bearingDeg: cx < 0.4 ? -30 : (cx > 0.6 ? 30 : 0),
          direction: VisionDirection.unknown,
          source: feedId,
          timestamp: now,
          model: 'frame-motion-gate',
        ));
      }
      return;
    }
    _trigger.arm();
    final detections = await _trigger.evaluate(
      VisionFrame(
        width: small.width,
        height: small.height,
        bytes: small.rgbBytes,
      ),
    );
    for (final d in detections) {
      if (!_out.isClosed) _out.add(d);
    }
  }

  @override
  Future<void> stop() async {
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _running = false;
    try {
      await _session?.stopPreview();
    } catch (_) {}
    try {
      await _session?.close();
    } catch (_) {}
    _session?.dispose();
    _session = null;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _running = false;
    _pollTimer?.cancel();
    _pollTimer = null;
    _announceTimer?.cancel();
    _announceTimer = null;
    try {
      _session?.dispose();
    } catch (_) {}
    _session = null;
    _out.close();
    latestFrame.dispose();
    unawaited(_announceController?.close());
    _announceController = null;
  }
}

/// Universal camera interface: polls UVC discovery and keeps the
/// [VisionService] feed set in sync with what is physically
/// plugged in. Plug a camera in -> it is attached and started
/// within one poll interval; unplug it -> detached and disposed.
/// No per-camera setup, no OAK-only path. Discovery failures are
/// recorded in [statusLine], never thrown; a failed camera start
/// stays attached with its honest status line and is retried on
/// replug (it leaves the discovered set first).
class UvcCameraManager {
  UvcCameraManager({
    required this.vision,
    UvcDiscovery? discovery,
    UvcCameraFeed Function(UvcCameraInfo camera)? feedFactory,
    this.pollInterval = const Duration(seconds: 3),
    this.onChanged,
  })  : discovery = discovery ?? FfiUvcDiscovery(),
        _feedFactory = feedFactory;

  final VisionService vision;
  final UvcDiscovery discovery;
  final Duration pollInterval;
  final void Function()? onChanged;
  final UvcCameraFeed Function(UvcCameraInfo camera)? _feedFactory;
  final Map<String, UvcCameraFeed> _feeds = {};
  Timer? _timer;
  bool _polling = false;
  Future<void>? _pollFuture;
  bool _stopped = false;
  String _statusLine = 'Camera auto-connect starting…';

  List<UvcCameraInfo> get cameras =>
      _feeds.values.map((f) => f.camera).toList();

  /// Live feeds, one per connected camera — the split-screen
  /// tiles render from these.
  List<UvcCameraFeed> get feeds => _feeds.values.toList();
  String get statusLine => _statusLine;

  void start() {
    if (_timer != null) return;
    _stopped = false;
    _pollFuture = pollOnce();
    _timer = Timer.periodic(pollInterval, (_) => _pollFuture = pollOnce());
  }

  Future<void> pollOnce() async {
    if (_polling || _stopped) return;
    _polling = true;
    try {
      final found = await discovery.discover();
      if (_stopped) return;
      if (!discovery.available) {
        _statusLine = discovery.statusLine;
        onChanged?.call();
        return;
      }
      final foundIds = found.map((c) => c.id).toSet();
      var changed = false;
      for (final id in _feeds.keys.toList()) {
        if (!foundIds.contains(id)) {
          final feed = _feeds.remove(id)!;
          try {
            await vision.detachFeed(feed);
          } catch (_) {}
          changed = true;
        }
      }
      if (_stopped) return;
      for (final cam in found) {
        if (_feeds.containsKey(cam.id)) continue;
        final feed = _feedFactory?.call(cam) ??
            UvcCameraFeed(camera: cam, discovery: discovery);
        _feeds[cam.id] = feed;
        vision.attachFeed(feed);
        // List-first (Dec 15): never start capture
        // for a deactivated camera, even on hub restart /
        // hot-plug before the camera screen loads.
        try {
          final prefs = await SharedPreferences.getInstance();
          final active =
              prefs.getStringList('camera_tile_active_v1') ?? const [];
          if (!active.contains(feed.feedId)) {
            await feed.setEnabled(false);
          }
        } catch (_) {
          // Fail closed: deactivated is the default.
          await feed.setEnabled(false);
        }
        await feed.start();
        if (_stopped) {
          _feeds.remove(cam.id);
          try {
            await vision.detachFeed(feed);
          } catch (_) {}
          return;
        }
        changed = true;
      }
      final newStatus = _feeds.isEmpty
          ? 'No USB camera detected — plug one in and it connects.'
          : _feeds.values.map((f) => f.statusLine).join(' ');
      if (newStatus != _statusLine) changed = true;
      _statusLine = newStatus;
      if (changed) onChanged?.call();
    } catch (e) {
      _statusLine = 'Camera auto-connect error: $e';
    } finally {
      _polling = false;
    }
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    try {
      await _pollFuture;
    } catch (_) {}
    for (final feed in _feeds.values.toList()) {
      await vision.detachFeed(feed);
    }
    _feeds.clear();
  }
}
