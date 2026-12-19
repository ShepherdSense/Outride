/// Shared universal-camera hub (Dec 14 2026, Jeremy): ONE
/// [VisionService] + [UvcCameraManager] for the whole app, so
/// the AI tab and the Sensors → Camera split-screen share the
/// same auto-connected USB cameras instead of fighting over
/// the devices. Refcounted: first acquirer starts it, last
/// release stops it.
///
/// Feeds: OAK bridge + vision-node bridge (class-detector
/// paths) and every plugged-in UVC camera (motion-only until
/// a class detector lands). Corroboration-only, class-only,
/// never person ID — [VisionService] enforces the person
/// filter at ingest; vision never touches the RF tripwire.
library;

import 'dart:async';

import 'chat_vision.dart';
import 'eud_camera_feed.dart';
import 'eud_camera_protocol.dart';
import 'oak_bridge_feed.dart';
import 'oak_network_discovery.dart';
import 'picam_network_discovery.dart';
import 'uvc_camera_feed.dart';
import 'vision_bridge_feed.dart';

class UniversalCameraHub {
  UniversalCameraHub._();

  static VisionService? _vision;
  static UvcCameraManager? _uvc;
  static OakNetworkDiscovery? _oakNet;
  static EudCameraFeed? _eud;
  static PiCamNetworkDiscovery? _picamNet;
  static int _refs = 0;
  static Future<void>? _teardown;
  static final Set<void Function()> _listeners = {};

  static VisionService? get vision => _vision;
  static UvcCameraManager? get uvc => _uvc;

  /// Live UVC feeds (one per connected camera), empty when
  /// the hub is not running or nothing is plugged in.
  static List<UvcCameraFeed> get cameraFeeds => _uvc?.feeds ?? const [];

  static List<OakNetworkDevice> get oakDevices => _oakNet?.devices ?? const [];

  /// Auto-discovered LAN PiCams (RTSP 8554 / MJPEG 8080),
  /// empty when none answered. No manual picking, ever.
  static List<PiCamDevice> get picamDevices => _picamNet?.devices ?? const [];

  /// EUD phone cameras heard on UDP 49160 (live + gone-quiet;
  /// tiles render stale honestly). Auto-connect: the announce
  /// carries the MJPEG URL, no manual picking.
  static List<EudCameraDevice> get eudDevices =>
      _eud?.knownDevices ?? const [];

  static String get statusLine {
    final uvc = _uvc?.statusLine;
    if (uvc == null) {
      return 'Camera auto-connect not started — open Camera or the AI tab.';
    }
    final parts = [
      uvc,
      _oakNet?.statusLine,
      _picamNet?.statusLine,
      if (_eud != null && _eud!.knownDevices.isNotEmpty) _eud!.statusLine,
    ].whereType<String>().join(' ');
    return parts;
  }

  static void addListener(void Function() listener) => _listeners.add(listener);
  static void removeListener(void Function() listener) =>
      _listeners.remove(listener);

  static void _notify() {
    for (final l in _listeners.toList()) {
      try {
        l();
      } catch (_) {}
    }
  }

  /// Start (or join) the hub. Pair every acquire with
  /// [release].
  static VisionService acquire() {
    _refs++;
    // Resurrect a hub still tearing down rather than opening
    // the same USB cameras twice (review Dec 14). The pending
    // teardown checks _refs before stopping anything.
    if (_vision != null) return _vision!;
    final vision = VisionService();
    vision.attachFeed(OakBridgeFeed());
    vision.attachFeed(VisionBridgeFeed());
    _eud = EudCameraFeed(onChanged: _notify);
    vision.attachFeed(_eud!);
    unawaited(vision.startAll());
    _uvc = UvcCameraManager(vision: vision, onChanged: _notify)..start();
    _oakNet = OakNetworkDiscovery(onChanged: _notify)..start();
    _picamNet = PiCamNetworkDiscovery(onChanged: _notify)..start();
    _vision = vision;
    return vision;
  }

  static void release() {
    if (_refs > 0) _refs--;
    if (_refs > 0) return;
    final vision = _vision;
    final uvc = _uvc;
    if (vision == null) return;
    // Keep _vision/_uvc set during teardown so a quick
    // re-acquire resurrects this hub; teardown aborts if
    // refs came back.
    _teardown = () async {
      await Future<void>.delayed(const Duration(
          seconds: 2)); // grace: quick back-and-reopen resurrects
      if (_refs > 0) return; // resurrected
      _vision = null;
      _uvc = null;
      _oakNet?.stop();
      _oakNet = null;
      _picamNet?.stop();
      _picamNet = null;
      // Stop EUD before the uvc await below: its prune timer
      // must not outlive teardown if uvc.stop stalls (caught
      // by camera screen pending-timer test). Dispose still
      // happens via vision.dispose().
      unawaited(_eud?.stop() ?? Future<void>.value());
      _eud = null;
      await uvc?.stop();
      await vision.stopAll();
      vision.dispose();
      _notify();
    }();
    unawaited(_teardown!);
  }
}
