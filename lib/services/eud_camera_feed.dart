/// Hub side of the EUD camera sensor (Dec 15 2026).
/// EXPERIMENTAL, UNVERIFIED on a real EUD.
///
/// Listens on the shared UDP 49160 hub for `eud:*` camera
/// announces and keeps the device registry the universal-camera
/// tiles auto-connect from (MJPEG URL rides the announce).
///
/// Sightings deliberately do NOT flow through this feed: the
/// EUD emits `VISION` (ingested by VisionBridgeFeed into the
/// vision layer) and `DETECT` (ingested by GenericSensorDriver
/// into the corroboration store). Re-emitting them here would
/// double-count one sighting. This feed owns discovery +
/// liveness only, and forwards announces to the VisionService
/// camera registry like the other camera feeds.
///
/// Corroboration-only, class-only, never person ID — enforced
/// at the producer ([eudFilterSightings]) and again by the
/// VisionService person filter.
library;

import 'dart:async';
import 'dart:convert';

import 'chat_vision.dart';
import 'eud_camera_protocol.dart';
import 'node_udp_hub.dart';

class EudCameraFeed implements VisionFeed {
  EudCameraFeed({this.onChanged});

  /// Hub UI refresh hook (device appeared / went stale).
  final void Function()? onChanged;

  final StreamController<VisionCameraState> _announces =
      StreamController<VisionCameraState>.broadcast();
  final Map<String, EudCameraDevice> _devices = {};
  Timer? _pruneTimer;
  bool _listening = false;
  int _startGen = 0;
  bool _disposed = false;
  String? _lastError;

  @override
  String get feedId => 'eud-camera';

  @override
  String get label => 'EUD camera';

  /// Live (non-stale) EUD cameras, freshest announce first.
  List<EudCameraDevice> get devices {
    final now = DateTime.now();
    final live = _devices.values.where((d) => !d.isStaleAt(now)).toList()
      ..sort((a, b) => b.lastAnnounceAt.compareTo(a.lastAnnounceAt));
    return List.unmodifiable(live);
  }

  /// All known EUD cameras including gone-quiet ones (the tile
  /// shows stale honestly instead of vanishing silently).
  List<EudCameraDevice> get knownDevices {
    final all = _devices.values.toList()
      ..sort((a, b) => a.sensorId.compareTo(b.sensorId));
    return List.unmodifiable(all);
  }

  @override
  bool get available => devices.isNotEmpty;

  @override
  String get statusLine {
    final live = devices;
    if (live.isNotEmpty) {
      return '${live.length} EUD camera${live.length == 1 ? '' : 's'} '
          'connected (UDP 49160 announce).';
    }
    if (_devices.isNotEmpty) {
      return 'EUD camera gone quiet — enable it on the phone and '
          'it rejoins automatically.';
    }
    if (_lastError != null) return 'EUD camera listen failed: $_lastError';
    return 'No EUD camera yet — enable EUD camera on an Android '
        'phone on this network and it appears here automatically.';
  }

  /// Sightings ride VISION/DETECT through the existing feeds —
  /// see the library doc. Never emits, by design.
  @override
  Stream<VisionDetection> get detections => const Stream.empty();

  @override
  Stream<VisionCameraState> get cameraAnnounces => _announces.stream;

  void _onDatagram(String text) {
    try {
      final decoded = jsonDecode(text.trim());
      if (decoded is! Map<String, dynamic>) return;
      final device = parseEudAnnounceJson(decoded);
      if (device == null) return;
      final prev = _devices[device.sensorId];
      _devices[device.sensorId] = device;
      // Notify on appearance AND on material change (stream
      // URL learned/changed, detector/battery/thermal flip) —
      // a tile keyed on the old URL must reconnect.
      final changed = prev == null ||
          prev.streamUrl != device.streamUrl ||
          prev.detectorStatus != device.detectorStatus ||
          prev.batteryPct != device.batteryPct ||
          prev.thermal != device.thermal ||
          prev.isStale != device.isStale;
      // Forward to the VisionService registry (same parser the
      // OAK/vision bridges use) so narration/integrations see
      // the camera with its detector health.
      final state = parseVisionCameraAnnounceJson(decoded);
      if (state != null && !_announces.isClosed) _announces.add(state);
      if (changed) onChanged?.call();
    } catch (_) {
      // Not JSON / not ours — other drivers' traffic passes by.
    }
  }

  /// Test seam: feed one datagram without the hub.
  void datagramForTest(String text) => _onDatagram(text);

  @override
  Future<void> start() async {
    // Hub teardown can dispose this feed before VisionService
    // .startAll (unawaited, sequential) reaches it; a start
    // after dispose must not resurrect timers/sockets.
    if (_listening || _disposed) return;
    _listening = true;
    final gen = ++_startGen;
    try {
      await NodeUdpHub.ensureListening(_onDatagram);
      _lastError = NodeUdpHub.lastError;
    } catch (e) {
      _lastError = '$e';
    }
    // Stopped while the socket bind was in flight: do not
    // resurrect the prune timer after stop() already ran
    // (leaked periodic timer; caught by camera screen test).
    if (!_listening || gen != _startGen) return;
    // Staleness is time-based; tick so tiles flip to gone-quiet
    // even when no new datagram arrives to trigger a rebuild.
    _pruneTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
      final before = devices.length;
      final cutoff = DateTime.now().subtract(const Duration(minutes: 10));
      _devices.removeWhere((_, d) => d.lastAnnounceAt.isBefore(cutoff));
      if (devices.length != before) onChanged?.call();
    });
  }

  @override
  Future<void> stop() async {
    if (!_listening) return;
    _listening = false;
    _startGen++;
    _pruneTimer?.cancel();
    _pruneTimer = null;
    NodeUdpHub.release(_onDatagram);
  }

  @override
  void dispose() {
    _disposed = true;
    _startGen++;
    if (_listening) {
      NodeUdpHub.release(_onDatagram);
      _listening = false;
    }
    _pruneTimer?.cancel();
    _pruneTimer = null;
    _announces.close();
  }
}
